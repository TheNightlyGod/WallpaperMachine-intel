import AppKit
import Darwin
import ImageIO
import SwiftUI

/// Liquid Glass uses the system blur in a window and a tinted still inside a native Full-Screen
/// Space. Solid mode and Reduce Transparency use the theme's opaque background.
struct WindowGlassBackdrop: View {
  var presentation: PanelPresentation? = nil
  var settledPoster: (@MainActor (UInt32) -> Data?)? = nil
  var desktopImageURL: (NSScreen) -> URL? = { NSWorkspace.shared.desktopImageURL(for: $0) }

  @Environment(\.panelTheme) private var theme
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  var body: some View {
    if !theme.isLiquidGlass || reduceTransparency {
      theme.surface.background.color
    } else if theme.isFullScreen {
      FullScreenGlassBackdrop(
        presentation: presentation, settledPoster: settledPoster, desktopImageURL: desktopImageURL
      ).id(presentation?.window.map(ObjectIdentifier.init))
    } else {
      ZStack {
        BehindWindowVisualEffect()
        theme.backgroundFill(reduceTransparency: false)
      }
    }
  }
}

private struct FullScreenGlassBackdrop: View {
  let presentation: PanelPresentation?
  let settledPoster: (@MainActor (UInt32) -> Data?)?
  let desktopImageURL: (NSScreen) -> URL?

  @State private var picture: FullScreenDesktopPicture?
  @State private var displayID: UInt32?

  var body: some View {
    FullScreenGlassSurface(picture: picture)
    .onAppear(perform: updateDisplay)
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) {
      guard let window = $0.object as? NSWindow, window === presentation?.window else { return }
      updateDisplay()
    }
    .task(id: displayID) { [displayID] in
      guard !Task.isCancelled, let displayID, let screen = presentation?.window?.screen,
        SystemDisplays.id(of: screen) == displayID
      else { return }
      let poster = settledPoster?(displayID)
      let url = poster == nil ? desktopImageURL(screen) : nil
      guard poster != nil || url != nil else { return }
      let still = await Task.detached(priority: .utility) {
        FullScreenDesktopPicture.load(poster: poster, systemURL: url)
      }.value
      if !Task.isCancelled, self.displayID == displayID { picture = still }
    }
    .accessibilityHidden(true)
    .allowsHitTesting(false)
  }

  private func updateDisplay() {
    guard let window = presentation?.window, window.styleMask.contains(.fullScreen),
      let screen = window.screen, let id = SystemDisplays.id(of: screen), id != displayID
    else { return }
    picture = nil
    displayID = id
  }
}

struct FullScreenGlassSurface: View {
  let picture: FullScreenDesktopPicture?
  @Environment(\.panelTheme) private var theme

  var body: some View {
    let accent = theme.accent.base
    let background = theme.surface.background
    let gradient = [PanelTheme.blend(accent, over: background, opacity: 0.6), theme.surface.surface,
      PanelTheme.blend(accent, over: background, opacity: 0.22)]
    let colors = picture?.colors ?? GlassColorRange(gradient)
    ZStack {
      if let picture {
        GeometryReader { geometry in
          Image(decorative: picture.image, scale: 1)
            .resizable()
            .interpolation(.medium)
            .scaledToFill()
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
      } else {
        LinearGradient(
          colors: gradient.map(\.color),
          startPoint: .topLeading, endPoint: .bottomTrailing)
      }
      theme.surface.background.color.opacity(theme.fullScreenBackgroundOpacity(
        against: theme.appearance == .dark ? colors.lightest : colors.darkest))
    }
  }
}

struct FullScreenDesktopPicture: Sendable {
  let image: CGImage
  let colors: GlassColorRange
  private static let size = 12

  static func load(poster: Data?, systemURL: URL?) -> Self? {
    let thumbnail = poster.flatMap { DesktopWallpaperFrames.thumbnail($0, maxPixelSize: size) }
      ?? systemURL.flatMap(systemThumbnail)
    guard let thumbnail, let frame = DesktopPosterFrame.rgba(thumbnail), let image = frame.cgImage()
    else { return nil }
    let pixels = frame.pixels
    let samples: [PanelColor] = stride(from: 0, to: pixels.count, by: 4).map { offset in
      let r = UInt32(pixels[offset]) << 16
      let g = UInt32(pixels[offset + 1]) << 8
      let b = UInt32(pixels[offset + 2])
      return PanelColor(rgb: r | g | b)
    }
    let colors = GlassColorRange(samples)
    return Self(image: image, colors: colors)
  }

  private static func systemThumbnail(_ url: URL) -> CGImage? {
    guard let url = trustedSystemPicture(url),
      let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return nil }

    let index = CGImageSourceGetPrimaryImageIndex(source)
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      supportedSystemDimensions(width: width, height: height)
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: size,
      kCGImageSourceSubsampleFactor: 8,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
  }

  /// Bound decoder work by source pixels even when the encoded file is small.
  static func supportedSystemDimensions(width: Int, height: Int) -> Bool {
    (1...8192).contains(width) && (1...8192).contains(height) && width * height <= 40_000_000
  }

  private static func trustedSystemPicture(_ url: URL) -> URL? {
    func inWallpaperFolder(_ path: String) -> Bool {
      path.hasPrefix("/System/Library/Desktop Pictures/") || path.hasPrefix("/System/Library/Wallpapers/")
    }
    // Check the logical path before any file lookup. The OS's default alias is also accepted,
    // provided its target is an image inside a wallpaper folder on the sealed boot volume.
    guard url.isFileURL, url.host?.isEmpty != false, !url.pathComponents.contains(".."),
      inWallpaperFolder(url.path) || url.path == "/System/Library/CoreServices/DefaultDesktop.heic"
    else { return nil }
    let resolved = url.resolvingSymlinksInPath()
    guard inWallpaperFolder(resolved.path),
      ["heic", "heif", "jpg", "jpeg", "png"].contains(resolved.pathExtension.lowercased())
    else { return nil }
    var volume = statfs()
    let systemVolume = UInt32(MNT_ROOTFS | MNT_RDONLY)
    guard statfs(resolved.path, &volume) == 0, volume.f_flags & systemVolume == systemVolume
    else { return nil }
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_CAPABILITIES)
    var result: (length: UInt32, volume: vol_capabilities_attr_t) = (0, .init())
    let sealed = UInt32(VOL_CAP_FMT_SEALED)
    guard getattrlist(resolved.path, &attributes, &result, MemoryLayout.size(ofValue: result), 0) == 0,
      result.volume.capabilities.0 & result.volume.valid.0 & sealed == sealed
    else { return nil }
    return resolved
  }
}

/// Per-channel bounds also cover colours interpolated when the tiny picture fills the display.
struct GlassColorRange: Sendable {
  let darkest: PanelColor
  let lightest: PanelColor

  init(_ colors: [PanelColor]) {
    var low: UInt32 = 0, high: UInt32 = 0
    for shift: UInt32 in [16, 8, 0] {
      let channels = colors.map { ($0.rgb >> shift) & 255 }
      low |= (channels.min() ?? 0) << shift
      high |= (channels.max() ?? 255) << shift
    }
    darkest = PanelColor(rgb: low)
    lightest = PanelColor(rgb: high)
  }
}

extension PanelTheme {
  /// Fit the clearest tint to the still's limiting colour, then strengthen it along the slider.
  /// Cover muted and accent ink on the canvas and on secondary panes at their clearest, including Now Playing.
  func fullScreenBackgroundOpacity(against sample: PanelColor) -> Double {
    var clear = 0.65
    var solid = 1.0
    for _ in 0..<8 {
      let opacity = (clear + solid) / 2
      let canvas = Self.blend(surface.background, over: sample, opacity: opacity)
      let pane = Self.blend(surface.surface, over: canvas, opacity: Self.clearestPanelOpacity)
      // The Now Playing hover fill lightens a dark pane underneath its muted subtitle.
      let paneLimit = appearance == .dark
        ? Self.blend(PanelColor(rgb: surface.hover.rgb), over: pane, opacity: surface.hover.alpha) : pane
      // Allow for 8-bit rounding in the window compositor.
      if min(
        surface.muted.contrast(with: canvas),
        surface.muted.contrast(with: paneLimit),
        accent.accent.contrast(with: canvas),
        accent.accent.contrast(with: paneLimit)
      ) >= 4.65 {
        solid = opacity
      } else {
        clear = opacity
      }
    }
    return solid + (1 - solid) * 0.8 * (1 - glassFactor)
  }

  static func blend(_ color: PanelColor, over backdrop: PanelColor, opacity: Double) -> PanelColor {
    var rgb: UInt32 = 0
    for shift: UInt32 in [16, 8, 0] {
      let front = Double((color.rgb >> shift) & 255)
      let back = Double((backdrop.rgb >> shift) & 255)
      rgb |= UInt32((back + (front - back) * opacity).rounded()) << shift
    }
    return PanelColor(rgb: rgb)
  }
}

/// An `NSVisualEffectView` that blurs what lies behind the window (desktop, wallpaper, other
/// windows) without touching the window's title bar constraints.
private struct BehindWindowVisualEffect: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.blendingMode = .behindWindow
    view.material = .hudWindow
    view.state = .active
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {
    if view.blendingMode != .behindWindow { view.blendingMode = .behindWindow }
    if view.material != .hudWindow { view.material = .hudWindow }
    if view.state != .active { view.state = .active }
  }
}
