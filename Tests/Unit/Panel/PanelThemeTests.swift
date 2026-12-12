import AppKit
import SwiftUI
import XCTest

@testable import WallpaperMachine

@MainActor
final class PanelThemeTests: PanelTestCase {
  /// An offscreen window whose `.fullScreen` style mask can be toggled without entering a Space.
  private final class FullScreenStyleWindow: NSWindow {
    var simulatedFullScreen = false

    override var styleMask: NSWindow.StyleMask {
      get {
        var mask = super.styleMask
        if simulatedFullScreen {
          mask.insert(.fullScreen)
        } else {
          mask.remove(.fullScreen)
        }
        return mask
      }
      set {
        simulatedFullScreen = newValue.contains(.fullScreen)
        super.styleMask = newValue.subtracting(.fullScreen)
      }
    }
  }
  /// What a view below the root modifier saw the last time it was drawn.
  private final class Seen {
    var theme: PanelTheme?
    var locale: Locale?
    var draws = 0
  }

  private struct Probe: View {
    let seen: Seen
    @Environment(\.panelTheme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
      seen.theme = theme
      seen.locale = locale
      seen.draws += 1
      return Color.clear.frame(width: 20, height: 20)
    }
  }

  private func preferences(
    accent: String = "#80bbff", tone: AppThemePreferences.Tone = .neutral
  ) -> AppThemePreferences {
    var preferences = AppThemePreferences()
    preferences.accent = accent
    preferences.tone = tone
    return preferences
  }

  /// Draws the probe without showing a window: the hosting view sits in a window that is never ordered.
  private func host(
    _ seen: Seen, theme: AppThemeStore, locale: PanelLocale, dark: Bool = false
  ) -> (NSHostingView<some View>, NSWindow) {
    let view = NSHostingView(rootView: Probe(seen: seen).panelTheme(theme: theme, locale: locale))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 80, height: 80), styleMask: [.titled],
      backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = view
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    view.layoutSubtreeIfNeeded()
    return (view, window)
  }

  private func settle(_ view: NSView) {
    for _ in 0..<4 {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
      view.layoutSubtreeIfNeeded()
    }
  }

  func testThemeDerivesFromThePreferencesAndTheResolvedAppearance() {
    let warm = PanelTheme(preferences: preferences(accent: "#ffd60a", tone: .warm), appearance: .dark)
    XCTAssertEqual(warm.accent, AccentPalette(accent: "#ffd60a", appearance: .dark))
    XCTAssertEqual(warm.surface, SurfacePalette(tone: .warm, appearance: .dark))
    XCTAssertEqual(warm.accent.onPrimary.hex, "#14161a")
    XCTAssertEqual(warm.tone, .warm)
    let light = PanelTheme(appearance: .light)
    XCTAssertEqual(light.accent.base.hex, AccentPalette.defaultAccent)
    XCTAssertNotEqual(light.accent.accent, PanelTheme(appearance: .dark).accent.accent)
  }

  func testASeasonStandsInForThePersonsAccentAndToneWhileItIsOn() {
    let own = preferences(accent: "#30d158", tone: .cool)
    for appearance in [PanelAppearance.light, .dark] {
      for season in Season.allCases {
        let themed = PanelTheme(preferences: own, season: season, appearance: appearance)
        XCTAssertEqual(themed.season, season)
        XCTAssertEqual(themed.surface, SurfacePalette(season: season, appearance: appearance))
        XCTAssertEqual(themed.accent, AccentPalette(accent: season.accent, appearance: appearance))
        XCTAssertEqual(themed.tone, .cool, "The person's tone is still what they chose")
      }
      let everyday = PanelTheme(preferences: own, appearance: appearance)
      XCTAssertEqual(everyday.surface, SurfacePalette(tone: .cool, appearance: appearance))
      XCTAssertEqual(everyday.accent.base.hex, "#30d158")
    }
  }

  func testLiquidGlassOpacityCurveScalesWithTransparencyAndRespectsReduceTransparency() {
    var prefs = AppThemePreferences()
    let solid = PanelTheme(preferences: prefs, appearance: .dark)
    XCTAssertFalse(solid.isLiquidGlass)
    XCTAssertEqual(solid.windowBackgroundOpacity(reduceTransparency: false), 1)
    XCTAssertEqual(solid.panelSurfaceOpacity(reduceTransparency: false), 1)
    XCTAssertEqual(solid.cardSurfaceOpacity(reduceTransparency: false), 1)
    XCTAssertEqual(solid.seasonalGroundOpacity(reduceTransparency: false), 1)

    prefs.windowStyle = .liquidGlass
    prefs.glassTransparency = 0
    let frosted = PanelTheme(preferences: prefs, appearance: .dark)
    prefs.glassTransparency = 50
    let balanced = PanelTheme(preferences: prefs, appearance: .dark)
    prefs.glassTransparency = 100
    let clear = PanelTheme(preferences: prefs, appearance: .dark)

    XCTAssertTrue(balanced.isLiquidGlass)
    XCTAssertGreaterThan(
      frosted.windowBackgroundOpacity(reduceTransparency: false),
      balanced.windowBackgroundOpacity(reduceTransparency: false))
    XCTAssertGreaterThan(
      balanced.windowBackgroundOpacity(reduceTransparency: false),
      clear.windowBackgroundOpacity(reduceTransparency: false))
    XCTAssertGreaterThan(
      clear.windowBackgroundOpacity(reduceTransparency: false), 0.1,
      "Background tint keeps a contrast floor at 100%")
    XCTAssertGreaterThan(
      clear.cardSurfaceOpacity(reduceTransparency: false),
      clear.windowBackgroundOpacity(reduceTransparency: false),
      "Cards stay more grounded than the canvas for readability")

    for theme in [frosted, balanced, clear] {
      XCTAssertEqual(theme.windowBackgroundOpacity(reduceTransparency: true), 1)
      XCTAssertEqual(theme.panelSurfaceOpacity(reduceTransparency: true), 1)
      XCTAssertEqual(theme.cardSurfaceOpacity(reduceTransparency: true), 1)
      XCTAssertEqual(theme.seasonalGroundOpacity(reduceTransparency: true), 1)
    }

    for theme in [frosted, balanced, clear] {
      prefs.glassTransparency = theme.glassTransparency
      let fullScreen = PanelTheme(preferences: prefs, appearance: .dark, isFullScreen: true)
      XCTAssertTrue(fullScreen.isLiquidGlass)
      for reduceTransparency in [false, true] {
        XCTAssertEqual(
          fullScreen.panelSurfaceOpacity(reduceTransparency: reduceTransparency),
          theme.panelSurfaceOpacity(reduceTransparency: reduceTransparency))
        XCTAssertEqual(
          fullScreen.cardSurfaceOpacity(reduceTransparency: reduceTransparency),
          theme.cardSurfaceOpacity(reduceTransparency: reduceTransparency))
        XCTAssertEqual(
          fullScreen.seasonalGroundOpacity(reduceTransparency: reduceTransparency),
          theme.seasonalGroundOpacity(reduceTransparency: reduceTransparency))
      }
    }
  }

  func testFullScreenTintKeepsMutedTextReadableThroughTheSlider() {
    let looks: [(AppThemePreferences.Tone, Season?)] = [
      (.neutral, nil), (.warm, nil), (.cool, nil), (.neutral, .halloween), (.neutral, .christmas),
    ]
    let samples = [PanelColor(rgb: 0), PanelColor(rgb: 0xffffff), PanelColor(rgb: 0x00aaed), PanelColor(rgb: 0xd60072)]
    for appearance in [PanelAppearance.dark, .light] {
      for (tone, season) in looks {
        for sample in samples {
          assertFullScreenTintContrast(appearance: appearance, tone: tone, season: season, sample: sample)
        }
      }
    }
  }

  private func assertFullScreenTintContrast(
    appearance: PanelAppearance, tone: AppThemePreferences.Tone, season: Season?, sample: PanelColor
  ) {
    var prefs = preferences(tone: tone)
    prefs.windowStyle = .liquidGlass
    var previous = 1.0
    for transparency in [0, 50, 100] {
      prefs.glassTransparency = transparency
      let theme = PanelTheme(preferences: prefs, season: season, appearance: appearance, isFullScreen: true)
      let tint = theme.fullScreenBackgroundOpacity(against: sample)
      XCTAssertLessThan(tint, previous)
      previous = tint
      let canvas = PanelTheme.blend(theme.surface.background, over: sample, opacity: tint)
      let context = "\(appearance), \(tone), \(String(describing: season)), \(transparency)%, source \(sample.hex)"
      assertFullScreenSurfacesContrast(theme: theme, canvas: canvas, context: context)
    }
  }

  private func assertFullScreenSurfacesContrast(theme: PanelTheme, canvas: PanelColor, context: String) {
    XCTAssertGreaterThanOrEqual(theme.surface.muted.contrast(with: canvas), 4.5, context)
    XCTAssertGreaterThanOrEqual(theme.accent.accent.contrast(with: canvas), 4.5, context)
    let bar = PanelTheme.blend(
      theme.surface.surface, over: canvas, opacity: theme.panelSurfaceOpacity(reduceTransparency: false))
    XCTAssertGreaterThanOrEqual(theme.accent.accent.contrast(with: bar), 4.5, context)
    if let season = theme.season {
      let seasonalDark = SurfacePalette(season: season, appearance: .dark)
      let ground = PanelTheme.blend(
        SeasonHorizon.ink(for: season), over: canvas,
        opacity: theme.seasonalGroundOpacity(reduceTransparency: false))
      let hover = PanelTheme.blend(
        PanelColor(rgb: seasonalDark.hover.rgb), over: ground, opacity: seasonalDark.hover.alpha)
      let pressed = PanelTheme.blend(
        PanelColor(rgb: seasonalDark.pressed.rgb), over: ground, opacity: seasonalDark.pressed.alpha)
      XCTAssertGreaterThanOrEqual(seasonalDark.muted.contrast(with: ground), 4.5, context)
      XCTAssertGreaterThanOrEqual(seasonalDark.muted.contrast(with: hover), 4.5, context)
      XCTAssertGreaterThanOrEqual(seasonalDark.muted.contrast(with: pressed), 4.5, context)
      return
    }
    XCTAssertGreaterThanOrEqual(theme.surface.muted.contrast(with: bar), 4.5, context)
    if theme.appearance == .dark {
      let hover = PanelTheme.blend(PanelColor(rgb: theme.surface.hover.rgb), over: bar, opacity: theme.surface.hover.alpha)
      XCTAssertGreaterThanOrEqual(theme.surface.muted.contrast(with: hover), 4.5, context)
    }
  }

  func testLiquidGlassBackdropStaysActiveInANonKeyWindow() throws {
    var prefs = AppThemePreferences()
    prefs.windowStyle = .liquidGlass
    prefs.glassTransparency = 100
    let hosting = NSHostingController(rootView: WindowGlassBackdrop()
      .environment(\.panelTheme, PanelTheme(preferences: prefs, appearance: .dark)))
    let window = ControlPanelWindow.make(contentViewController: hosting, delegate: nil)
    defer { window.close() }
    hosting.view.layoutSubtreeIfNeeded()

    func effect(in view: NSView) -> NSVisualEffectView? {
      view as? NSVisualEffectView ?? view.subviews.lazy.compactMap(effect(in:)).first
    }
    XCTAssertFalse(window.isKeyWindow)
    let backdrop = effect(in: hosting.view)
    if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
      XCTAssertNil(backdrop)
    } else {
      XCTAssertEqual(try XCTUnwrap(backdrop).state, .active)
    }
  }

  private func extremeDesktopPoster() throws -> Data {
    let row = Data(repeating: 255, count: 32 * 4) + Data(repeating: 0, count: 32 * 4)
    var pixels = Data()
    for _ in 0..<32 { pixels.append(row) }
    return try DesktopPosterEncoder.jpeg(pixels: pixels, width: 64, height: 32, bgra: false)
  }

  func testFullScreenGlassRendersReadableMutedInkOverTheExtremePicture() throws {
    let picture = try XCTUnwrap(FullScreenDesktopPicture.load(poster: extremeDesktopPoster(), systemURL: nil))
    for appearance in [PanelAppearance.dark, .light] {
      var prefs = preferences()
      prefs.windowStyle = .liquidGlass
      prefs.glassTransparency = 100
      let theme = PanelTheme(preferences: prefs, appearance: appearance, isFullScreen: true)
      let renderer = ImageRenderer(content: VStack(spacing: 0) {
        Color.clear.frame(height: 60)
        HStack {
          theme.surface.muted.color.frame(width: 8, height: 8)
          Spacer()
          theme.surface.muted.color.frame(width: 8, height: 8)
        }
        .padding(.horizontal, 20)
        .frame(height: 24)
        .background(appearance == .dark ? theme.surface.hover.color : .clear)
        .background(theme.surfaceFill(reduceTransparency: false))
      }
      .frame(width: 144)
      .background(FullScreenGlassSurface(picture: picture))
      .environment(\.panelTheme, theme))
      renderer.isOpaque = true
      let frame = try XCTUnwrap(renderer.cgImage.flatMap(DesktopPosterFrame.rgba))
      func colorAt(_ x: Int, _ y: Int) -> PanelColor {
        let offset = (y * frame.width + x) * 4
        let r = UInt32(frame.pixels[offset])
        let g = UInt32(frame.pixels[offset + 1])
        let b = UInt32(frame.pixels[offset + 2])
        return PanelColor(rgb: (r << 16) | (g << 8) | b)
      }
      let x = appearance == .dark ? 24 : 120
      let ink = colorAt(x, 72)
      XCTAssertEqual(ink, theme.surface.muted)
      XCTAssertGreaterThanOrEqual(ink.contrast(with: colorAt(x, 80)), 4.5)
    }
  }

  func testFullScreenDesktopPictureUsesSettledBytesAndDeclinesExternalURLs() throws {
    let poster = try extremeDesktopPoster()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    try poster.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    XCTAssertNil(FullScreenDesktopPicture.load(poster: nil, systemURL: file))
    XCTAssertNil(FullScreenDesktopPicture.load(poster: Data([0]), systemURL: nil))
    let remote = URL(string: "file://example.invalid/System/Library/CoreServices/DefaultDesktop.heic")
    XCTAssertNil(FullScreenDesktopPicture.load(poster: nil, systemURL: try XCTUnwrap(remote)))

    let picture = try XCTUnwrap(FullScreenDesktopPicture.load(poster: poster, systemURL: nil))
    XCTAssertEqual(picture.image.width, 12)
    XCTAssertEqual(picture.image.height, 6)
    XCTAssertEqual(picture.colors.darkest, PanelColor(rgb: 0))
    XCTAssertEqual(picture.colors.lightest, PanelColor(rgb: 0xffffff))
  }

  func testFullScreenDesktopPictureAcceptsTheDefaultSystemAlias() throws {
    let url = URL(fileURLWithPath: "/System/Library/CoreServices/DefaultDesktop.heic")
    try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "This macOS has no default HEIC alias")
    let picture = try XCTUnwrap(FullScreenDesktopPicture.load(poster: nil, systemURL: url))
    XCTAssertEqual(max(picture.image.width, picture.image.height), 12)
  }

  func testFullScreenSystemPicturesHaveASourcePixelBudget() {
    XCTAssertTrue(FullScreenDesktopPicture.supportedSystemDimensions(width: 6016, height: 6016))
    XCTAssertFalse(FullScreenDesktopPicture.supportedSystemDimensions(width: 8192, height: 8192))
    XCTAssertFalse(FullScreenDesktopPicture.supportedSystemDimensions(width: 8193, height: 1))
    XCTAssertFalse(FullScreenDesktopPicture.supportedSystemDimensions(width: 0, height: 2160))
  }

  func testControlPanelWindowStyleAppliesTranslucencyAndRespectsReduceTransparency() {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled],
      backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    ControlPanelWindow.applyWindowStyle(.liquidGlass, to: window, reduceTransparency: false)
    XCTAssertFalse(window.isOpaque)
    XCTAssertEqual(window.backgroundColor, .clear)
    XCTAssertFalse(window.titlebarAppearsTransparent, "Must never enable titlebarAppearsTransparent")

    ControlPanelWindow.applyWindowStyle(.liquidGlass, to: window, reduceTransparency: true)
    XCTAssertTrue(window.isOpaque)
    XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)

    ControlPanelWindow.applyWindowStyle(.solid, to: window, reduceTransparency: false)
    XCTAssertTrue(window.isOpaque)
    XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)
  }

  func testControlPanelWindowStyleTurnsOpaqueInFullScreenAndRestoresLiquidGlassOnExit() {
    let window = FullScreenStyleWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    ControlPanelWindow.applyWindowStyle(.liquidGlass, to: window, reduceTransparency: false)
    XCTAssertFalse(window.isOpaque)
    XCTAssertEqual(window.backgroundColor, .clear)

    window.simulatedFullScreen = true
    ControlPanelWindow.applyWindowStyle(.liquidGlass, to: window, reduceTransparency: false)
    XCTAssertTrue(window.isOpaque, "Native full-screen windows must stay opaque to avoid WindowServer auto-flattening")
    XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)

    window.simulatedFullScreen = false
    ControlPanelWindow.applyWindowStyle(.liquidGlass, to: window, reduceTransparency: false)
    XCTAssertFalse(window.isOpaque, "Exiting full screen must restore Liquid Glass translucency")
    XCTAssertEqual(window.backgroundColor, .clear)
  }

  func testLiquidGlassBackdropCoversFullPanelAndTurnsOpaqueInFullScreen() async throws {
    try await withPanel { panel in
      let controller = panel.controller
      controller.theme.setWindowStyle(.liquidGlass)
      try controller.theme.setGlassTransparency(100)
      PanelLocale.shared.bind(to: controller.appLanguage)

      let hosting = NSHostingController(
        rootView: AnyView(
          PanelRootView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(controller)
            .environment(\.panelImages, controller.images)))
      hosting.sizingOptions = []
      let size = NSSize(width: 960, height: 640)
      let window = FullScreenStyleWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.contentViewController = hosting
      window.setContentSize(size)
      ControlPanelWindow.applyWindowStyle(.liquidGlass, to: window, reduceTransparency: false)
      controller.presentation.attach(to: window)
      defer {
        controller.presentation.attach(to: nil)
        ControlPanelWindow.tearDown(window)
        window.close()
      }

      func effect(in view: NSView) -> NSVisualEffectView? {
        view as? NSVisualEffectView ?? view.subviews.lazy.compactMap(effect(in:)).first
      }

      settle(hosting.view)
      let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
      if !reduceTransparency {
        let backdrop = try XCTUnwrap(effect(in: hosting.view))
        XCTAssertEqual(backdrop.state, .active)
        XCTAssertEqual(backdrop.blendingMode, .behindWindow)
        XCTAssertEqual(backdrop.material, .hudWindow)
        let backdropFrame = backdrop.convert(backdrop.bounds, to: hosting.view)
        XCTAssertEqual(
          backdropFrame.height, hosting.view.bounds.height, accuracy: 1,
          "Liquid Glass backdrop must cover the full panel including NowPlayingBar")
      }

      window.simulatedFullScreen = true
      NotificationCenter.default.post(name: NSWindow.didEnterFullScreenNotification, object: window)
      settle(hosting.view)
      XCTAssertTrue(window.isOpaque, "Entering full screen must switch the window to opaque")
      XCTAssertEqual(window.backgroundColor, .windowBackgroundColor)
      XCTAssertNil(effect(in: hosting.view), "Full-screen panel must not host a behind-window visual effect view")

      NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
      NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
      settle(hosting.view)
      XCTAssertTrue(window.isOpaque, "Focus changes in full screen must keep the window opaque")
      XCTAssertNil(effect(in: hosting.view))

      window.simulatedFullScreen = false
      NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
      settle(hosting.view)
      if !reduceTransparency {
        XCTAssertFalse(window.isOpaque, "Exiting full screen must restore Liquid Glass window translucency")
        XCTAssertEqual(window.backgroundColor, .clear)
        let restored = try XCTUnwrap(effect(in: hosting.view))
        XCTAssertEqual(restored.state, .active)
      }
    }
  }

  func testRootModifierPutsTheSeasonOnAndTakesItOff() throws {
    let store = AppThemeStore(
      defaults: try TemporaryDefaults.make(for: self).defaults, now: { .noon(month: 10, day: 31) })
    let seen = Seen()
    let (view, window) = host(seen, theme: store, locale: PanelLocale(region: nil), dark: true)
    defer { window.close() }
    XCTAssertEqual(seen.theme?.season, .halloween, "Halloween week dresses the window by itself")
    XCTAssertEqual(seen.theme?.surface, SurfacePalette(season: .halloween, appearance: .dark))

    store.setHalloween(.off)
    settle(view)
    XCTAssertNil(seen.theme?.season)
    XCTAssertEqual(seen.theme?.surface, SurfacePalette(tone: .neutral, appearance: .dark))
    XCTAssertEqual(seen.theme?.accent.base.hex, AccentPalette.defaultAccent)
  }

  func testRootModifierPublishesThePalettesAndFollowsPreferenceChanges() throws {
    let store = AppThemeStore(
      defaults: try TemporaryDefaults.make(for: self).defaults, now: { .outsideAnySeason })
    let seen = Seen()
    let (view, window) = host(seen, theme: store, locale: PanelLocale(region: nil))
    defer { window.close() }
    XCTAssertEqual(seen.theme?.accent.base.hex, AccentPalette.defaultAccent)
    XCTAssertEqual(seen.theme?.surface, SurfacePalette(tone: .neutral, appearance: .light))

    try store.setAccent("#FFD60A")
    store.setTone(.cool)
    settle(view)
    XCTAssertEqual(seen.theme?.accent.base.hex, "#ffd60a")
    XCTAssertEqual(seen.theme?.surface, SurfacePalette(tone: .cool, appearance: .light))

    store.reset()
    settle(view)
    XCTAssertEqual(seen.theme?.accent.base.hex, AccentPalette.defaultAccent)
    XCTAssertEqual(seen.theme?.tone, .neutral)
  }

  func testRootModifierReadsTheResolvedAppearanceFromTheEnvironment() throws {
    let store = AppThemeStore(
      defaults: try TemporaryDefaults.make(for: self).defaults, now: { .outsideAnySeason })
    let seen = Seen()
    let (view, window) = host(seen, theme: store, locale: PanelLocale(region: nil), dark: true)
    defer { window.close() }
    XCTAssertEqual(seen.theme?.appearance, .dark)
    XCTAssertEqual(seen.theme?.surface.background.hex, "#1d1d1f")

    window.appearance = NSAppearance(named: .aqua)
    settle(view)
    XCTAssertEqual(seen.theme?.appearance, .light)
    XCTAssertEqual(seen.theme?.surface.background.hex, "#ffffff")
  }

  func testRootModifierPublishesTheLanguageLocaleAndFollowsTheLanguage() throws {
    let store = AppThemeStore(
      defaults: try TemporaryDefaults.make(for: self).defaults, now: { .outsideAnySeason })
    let language = AppLanguageStore(
      defaults: try TemporaryDefaults.make(for: self).defaults, systemLanguages: ["en"])
    let locale = PanelLocale(region: "US")
    locale.bind(to: language)
    let seen = Seen()
    let (view, window) = host(seen, theme: store, locale: locale)
    defer { window.close() }
    XCTAssertEqual(seen.locale?.identifier, "en_US")

    try language.set("ja")
    settle(view)
    XCTAssertEqual(seen.locale?.language.languageCode?.identifier, "ja")
    XCTAssertEqual(seen.locale?.region?.identifier, "US")

    try language.set("zh-Hant")
    settle(view)
    XCTAssertEqual(seen.locale?.language.script?.identifier, "Hant")
  }
}
