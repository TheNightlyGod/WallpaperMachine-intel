import SwiftUI

/// The overlay's root: the carousel in the app's theme and the panel's live language, over the
/// controller of this opening and its image pipeline.
struct WallpaperCarouselRoot: View {
  let controller: WallpaperCarouselController

  var body: some View {
    WallpaperCarouselView()
      .environment(controller)
      .environment(\.panelImages, controller.images)
      .panelTheme(theme: .shared, locale: .shared)
  }
}

/// The wallpaper carousel over a display: the wallpapers that can play as a row of slanted cards
/// on a dimmed desktop, the focused one wide in the middle, with the scopes above it and the keys
/// below. A click on a card brings it to the middle, a click on the middle one applies it, and a
/// click anywhere else closes the overlay.
///
/// Where the cards sit is `WallpaperCarouselModel.layout`; the keys and the scroll wheel arrive
/// through `WallpaperCarouselPanel`, so they work whatever holds the keyboard focus inside.
struct WallpaperCarouselView: View {
  typealias Model = WallpaperCarouselModel

  @Environment(WallpaperCarouselController.self) private var controller
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.displayScale) private var displayScale
  @Environment(\.panelTheme) private var theme

  /// How far the scopes and the keys stand from the focused card.
  private static let chromeSpacing: CGFloat = 36
  /// The least room kept under the keys and what stands below them.
  private static let bottomMargin: CGFloat = 16

  /// A wallpaper and where its card sits, identified by the wallpaper so a card keeps its picture
  /// while the row slides, and across a change of scope.
  private struct Placed: Identifiable, Equatable {
    let wallpaper: Model.Wallpaper
    let card: Model.Card
    var id: String { wallpaper.id }
  }

  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      let metrics = Model.Metrics(container: size)
      let placed = placedCards(in: size)
      ZStack {
        theme.surface.scrim.color
          .contentShape(Rectangle())
          .onTapGesture { controller.dismiss() }
          .accessibilityHidden(true)
        if placed.isEmpty {
          WallpaperCarouselCaption {
            if controller.browsing.filter.hasFilters {
              Text("No wallpapers match these filters")
            } else {
              Text("No wallpapers")
            }
          }
          .position(x: size.width / 2, y: size.height / 2)
        } else {
          row(placed)
        }
        HStack(spacing: 8) {
          if controller.scopes.count > 1 { WallpaperCarouselScopes() }
          WallpaperCarouselBrowseMenus()
            .fixedSize()
        }
        .frame(maxWidth: size.width * 0.9)
        .position(x: size.width / 2, y: size.height / 2 - metrics.cardHeight / 2 - Self.chromeSpacing)
        // Under the row: the keys, then the question about sharper previews until it is
        // answered, or how far their rendering is. On a display too short for all of it under
        // the row, it moves up over the cards' lower edge rather than off the screen: the space
        // above it gives way first, the margin below it last.
        VStack(spacing: 0) {
          Spacer(minLength: 0)
            .frame(maxHeight: size.height / 2 + metrics.cardHeight / 2 + Self.chromeSpacing - 13)
          VStack(spacing: 12) {
            WallpaperCarouselCaption { Text("← → to browse · Return to apply · Esc to close") }
              .accessibilityHidden(true)
            if let offer = controller.offer {
              WallpaperCarouselOffer(offer: offer)
            } else if let rendering = controller.rendering, let summary = rendering.summary {
              WallpaperCarouselRendering(summary: summary, isPaused: rendering.isPaused)
            }
          }
          .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: Self.bottomMargin).layoutPriority(-1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      .onChange(of: sharpPixels(metrics), initial: true) { _, pixels in
        controller.setSharpPixels(pixels)
      }
      .onChange(of: reduceMotion, initial: true) { _, reduced in
        controller.setAnimationsEnabled(!reduced)
      }
    }
    .ignoresSafeArea()
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("wallpaper-carousel")
    .accessibilityLabel(Text("Wallpaper carousel"))
    .accessibilityAction(.escape) { controller.dismiss() }
  }

  private func placedCards(in size: CGSize) -> [Placed] {
    guard let focus = controller.focus else { return [] }
    let items = controller.items
    return Model.layout(count: items.count, focus: focus, in: size).compactMap { card in
      items.indices.contains(card.index) ? Placed(wallpaper: items[card.index], card: card) : nil
    }
  }

  private func row(_ placed: [Placed]) -> some View {
    ZStack {
      ForEach(placed) { item in
        let card = item.card
        let sharp = controller.sharp.flatMap { $0.wallpaperID == item.id && card.isFocused ? $0.image : nil }
        WallpaperCarouselCard(
          wallpaper: item.wallpaper, card: card, cover: controller.cover(for: item.wallpaper), sharp: sharp,
          animation: card.isFocused && !reduceMotion ? controller.animationData : nil,
          isShown: item.id == controller.shownWallpaperID
        ) {
          controller.select(card.index)
        }
        .frame(width: card.frameSize.width, height: card.frameSize.height)
        .position(card.center)
        .opacity(card.opacity)
        // The focused card over its neighbours, each over the one farther out.
        .zIndex(Double(-abs(card.offset)))
      }
    }
    .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86), value: placed)
  }

  /// The focused card's long side in pixels, which is what its full picture is decoded for.
  private func sharpPixels(_ metrics: Model.Metrics) -> Int {
    let side = max(metrics.focusedWidth + metrics.cardHeight * Model.Metrics.slant, metrics.cardHeight)
    return Int((side * displayScale).rounded(.up))
  }
}

/// One card of the row: the wallpaper's cover inside a slanted, rounded outline, with a heart when
/// it is a favorite and a tick when the display shows it. The focused card also names its
/// wallpaper, and draws the full preview over the cover once that has been read.
private struct WallpaperCarouselCard: View {
  let wallpaper: WallpaperCarouselModel.Wallpaper
  let card: WallpaperCarouselModel.Card
  let cover: PanelImageSource?
  let sharp: DecodedPanelImage?
  let animation: Data?
  let isShown: Bool
  let action: () -> Void

  @Environment(\.displayScale) private var displayScale
  @Environment(\.panelTheme) private var theme

  /// How far the marks and the title keep from the card's edges.
  private static let inset: CGFloat = 12

  var body: some View {
    let outline = WallpaperCarouselSlant(slant: WallpaperCarouselModel.Metrics.slant, cornerRadius: card.isFocused ? 14 : 10)
    // One decode size for every card, so a card that takes the focus keeps the cover it has.
    PanelImage(source: cover, pointSize: CGFloat(WallpaperCarouselController.coverPixels) / max(displayScale, 1))
      .overlay {
        if let sharp {
          Image(decorative: sharp.cgImage, scale: 1)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .transition(.opacity)
        }
      }
      .overlay {
        if let animation {
          AnimatedPreview(data: animation, isPlaying: true)
            .allowsHitTesting(false)
            .transition(.identity)
        }
      }
      .overlay {
        // The cards beside the focused one step back a little.
        if !card.isFocused { theme.surface.scrimSubtle.color }
      }
      .background(theme.surface.mediaWell.color)
      .clipShape(outline)
      .overlay { outline.stroke(theme.surface.controlRim.color, lineWidth: 1) }
      .overlay(alignment: .topLeading) { marks }
      .overlay(alignment: .bottom) { if card.isFocused { title } }
      .shadow(color: Color(.sRGB, white: 0, opacity: 0.35), radius: card.isFocused ? 22 : 10, y: card.isFocused ? 10 : 4)
      .contentShape(outline)
      .onTapGesture(perform: action)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(Text(verbatim: wallpaper.title))
      .accessibilityValue(isShown ? Text("Active") : Text(verbatim: ""))
      .accessibilityAddTraits(card.isFocused ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction(.default, action)
      .accessibilityIdentifier("wallpaper-carousel-card")
  }

  /// The marks in the top left corner, clear of the slanted side.
  @ViewBuilder
  private var marks: some View {
    if isShown || wallpaper.isFavorite {
      HStack(spacing: 4) {
        if isShown {
          Image(systemName: "checkmark")
            .font(.panel(.mark))
            .foregroundStyle(theme.accent.onPrimary.color)
            .frame(width: 20, height: 20)
            .background(theme.accent.primary.color, in: Circle())
        }
        if wallpaper.isFavorite { TileMarkChip(.favorite) }
      }
      .padding(.top, Self.inset)
      .padding(.leading, card.lean + Self.inset / 2)
      .accessibilityHidden(true)
    }
  }

  /// The wallpaper's name over the foot of the focused card, in the middle of its bottom edge,
  /// which the slant puts to the left of the box's middle.
  private var title: some View {
    Text(verbatim: wallpaper.title)
      .font(.panel(.calloutStrong))
      .foregroundStyle(theme.surface.markGlyph.color)
      .lineLimit(1)
      .truncationMode(.tail)
      .padding(.horizontal, 10)
      .frame(minHeight: 24)
      .background(theme.surface.markFill.color, in: Capsule())
      .frame(maxWidth: max(card.width - 2 * Self.inset, 40))
      .padding(.bottom, Self.inset)
      .offset(x: -card.lean / 2 + WallpaperCarouselModel.Metrics.slant * (Self.inset + 12))
      .accessibilityHidden(true)
  }
}

/// A card's outline: a rectangle whose sides lean, so the top edge stands `slant` of the height
/// to the right of the bottom edge, with rounded corners.
struct WallpaperCarouselSlant: Shape {
  var slant: CGFloat
  var cornerRadius: CGFloat

  func path(in rect: CGRect) -> Path {
    let lean = rect.height * slant
    // Too narrow for its lean: an upright box is all there is room for.
    guard rect.width > lean + 2, rect.height > 0 else { return Path(rect) }
    let corners = [
      CGPoint(x: rect.minX + lean, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
      CGPoint(x: rect.maxX - lean, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
    ]
    let radius = max(0, min(cornerRadius, rect.height / 4, (rect.width - lean) / 4))
    var path = Path()
    path.move(to: CGPoint(x: (corners[0].x + corners[1].x) / 2, y: rect.minY))
    for index in 1...4 {
      path.addArc(tangent1End: corners[index % 4], tangent2End: corners[(index + 1) % 4], radius: radius)
    }
    path.closeSubpath()
    return path
  }
}

/// The scopes above the row: every wallpaper, the favorites and each collection, the chosen one
/// filled with the accent. More than fit scroll sideways, the chosen one kept in view.
private struct WallpaperCarouselScopes: View {
  @Environment(WallpaperCarouselController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    ViewThatFits(in: .horizontal) {
      chips
      ScrollViewReader { proxy in
        ScrollView(.horizontal, showsIndicators: false) { chips }
          .onChange(of: controller.scope, initial: true) { _, scope in
            proxy.scrollTo(scope, anchor: .center)
          }
      }
    }
    .padding(4)
    .background(theme.surface.markFill.color, in: Capsule())
    .clipShape(Capsule())
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("wallpaper-carousel-scopes")
  }

  private var chips: some View {
    HStack(spacing: 2) {
      ForEach(controller.scopes, id: \.self) { scope in
        let isChosen = scope == controller.scope
        Button { controller.setScope(scope) } label: {
          Text(verbatim: name(of: scope))
            .font(.panel(.label))
            .lineLimit(1)
            .foregroundStyle(isChosen ? theme.accent.onPrimary.color : theme.surface.markGlyph.color)
            .padding(.horizontal, 12)
            .frame(minHeight: 26)
            .background(isChosen ? theme.accent.primary.color : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .id(scope)
      }
    }
  }

  private func name(of scope: WallpaperCarouselModel.Scope) -> String {
    switch scope {
    case .all: L("All wallpapers")
    case .favorites: L("Favorites")
    case .collection(let id): controller.collectionNames[id] ?? L("Collection")
    }
  }
}

/// The question whether to render a sharp picture of every wallpaper in the background, asked under
/// the row, where the small previews it is about are in view, until the user answers it. The
/// answer is kept; Settings › Library & Steam holds the same choice as a switch afterwards.
private struct WallpaperCarouselOffer: View {
  let offer: WallpaperCarouselModel.RenderingOffer

  @Environment(WallpaperCarouselController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Render sharper previews for the wallpaper carousel?")
        .font(.panel(.sectionHeader))
        .foregroundStyle(theme.surface.markGlyph.color)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      Text(verbatim: L("Most wallpapers come with a small preview picture, which looks blurry in the carousel. WallpaperMachine can draw \(offer.wallpapers) of your wallpapers once in the background and keep a sharp picture of each. Web wallpapers are drawn without internet access. This takes about \(offer.minutes) min and uses the GPU while it runs. It waits while the Mac is on battery, and you can pause it or turn it off in Settings › Library & Steam."))
        .font(.panel(.callout))
        .foregroundStyle(theme.surface.markGlyph.color.opacity(0.85))
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        Button { controller.answerOffer(false) } label: {
          Text("Not now")
            .font(.panel(.control))
            .foregroundStyle(theme.surface.markGlyph.color)
            .padding(.horizontal, 14)
            .frame(minHeight: 28)
            .background(theme.surface.controlRim.color, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityIdentifier("wallpaper-carousel-offer-decline")
        Button { controller.answerOffer(true) } label: {
          Text("Render Previews")
            .font(.panel(.control))
            .foregroundStyle(theme.accent.onPrimary.color)
            .padding(.horizontal, 14)
            .frame(minHeight: 28)
            .background(theme.accent.primary.color, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityIdentifier("wallpaper-carousel-offer-accept")
      }
      .padding(.top, 4)
    }
    .padding(16)
    .frame(width: 520, alignment: .leading)
    .background(theme.surface.markFill.color, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(theme.surface.controlRim.color, lineWidth: 1)
    }
    // A click on the card's own words must not fall through to the backdrop and close the overlay.
    .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    .onTapGesture {}
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("wallpaper-carousel-offer")
  }
}

/// How far the background rendering of stills is, with the button that pauses it or lets it go
/// on, under the row while wallpapers are left.
private struct WallpaperCarouselRendering: View {
  let summary: String
  let isPaused: Bool

  @Environment(WallpaperCarouselController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    HStack(spacing: 8) {
      Text(verbatim: summary)
        .font(.panel(.callout))
        .foregroundStyle(theme.surface.markGlyph.color)
        .lineLimit(1)
      Button { controller.setRenderingPaused(!isPaused) } label: {
        Image(systemName: isPaused ? "play.fill" : "pause.fill")
          .font(.panel(.mark))
          .foregroundStyle(theme.accent.onPrimary.color)
          .frame(width: 20, height: 20)
          .background(theme.accent.primary.color, in: Circle())
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .focusable(false)
      .accessibilityLabel(isPaused ? Text("Resume") : Text("Pause"))
      .accessibilityIdentifier("wallpaper-carousel-rendering-pause")
    }
    .padding(.leading, 12)
    .padding(.trailing, 4)
    .frame(minHeight: 28)
    .background(theme.surface.markFill.color, in: Capsule())
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("wallpaper-carousel-rendering")
  }
}

/// A line of words on the dark capsule that reads over any desktop.
private struct WallpaperCarouselCaption<Content: View>: View {
  @ViewBuilder var content: Content

  @Environment(\.panelTheme) private var theme

  var body: some View {
    content
      .font(.panel(.callout))
      .foregroundStyle(theme.surface.markGlyph.color)
      .lineLimit(1)
      .padding(.horizontal, 12)
      .frame(minHeight: 26)
      .background(theme.surface.markFill.color, in: Capsule())
  }
}
