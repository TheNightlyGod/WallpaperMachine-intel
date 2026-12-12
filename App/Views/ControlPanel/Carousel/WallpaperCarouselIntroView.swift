import SwiftUI

/// The wallpaper carousel's introduction, shown once after an update into it
/// (`FeatureIntroduction.wallpaperCarousel`): a picture of the row of cards, what it does, and
/// **Set Up Shortcut**, which opens Settings › Keyboard shortcuts, or **Not now**.
struct WallpaperCarouselIntroView: View {
  let actions: FeatureIntroWindow.Actions
  @Environment(\.panelTheme) private var theme

  var body: some View {
    VStack(spacing: 0) {
      WallpaperCarouselIntroPicture()
        .frame(height: 276)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 0) {
        CapsuleBadge(style: .accent) {
          Image(systemName: "sparkles")
          Text("New Feature")
        }
        Text("Wallpaper Carousel")
          .font(.panel(.pageTitle))
          .foregroundStyle(theme.surface.text.color)
          .accessibilityAddTraits(.isHeader)
          .padding(.top, 10)
        Text("Pick a wallpaper from a row of preview cards, right over your desktop, without opening the control panel.")
          .font(.panel(.body))
          .foregroundStyle(theme.surface.muted.color)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 4)
        VStack(alignment: .leading, spacing: 14) {
          feature(
            "keyboard", color: SettingsSection.shortcuts.tileColor,
            title: Text("Open it from any app"),
            detail: Text("Record a keyboard shortcut for it, or choose Wallpaper Carousel in the menu bar menu."))
          feature(
            "arrow.left.arrow.right", color: SettingsSection.displays.tileColor,
            title: Text("Browse without the mouse"),
            detail: Text("Move with the arrow keys or by scrolling, press Return to apply and Esc to close."))
          feature(
            "square.stack.3d.down.right", color: SettingsSection.library.tileColor,
            title: Text("Narrow it down"),
            detail: Text("Switch between all wallpapers, your favorites and each collection."))
        }
        .padding(.top, 20)
        Text("You can record the shortcut any time in Settings › Keyboard shortcuts.")
          .font(.panel(.footnote))
          .foregroundStyle(theme.surface.muted.color)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.top, 18)
      }
      .padding(.horizontal, 28)
      .padding(.top, 20)
      .frame(maxWidth: .infinity, alignment: .leading)
      Spacer(minLength: 12)
      footer
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(theme.surface.background.color)
    .ignoresSafeArea(.container, edges: .top)
  }

  private func feature(_ symbol: String, color: Color, title: Text, detail: Text) -> some View {
    HStack(alignment: .top, spacing: 12) {
      SymbolTile(systemImage: symbol, color: color, size: .medium)
      VStack(alignment: .leading, spacing: 2) {
        title
          .font(.panel(.sectionHeader))
          .foregroundStyle(theme.surface.text.color)
        detail
          .font(.panel(.callout))
          .foregroundStyle(theme.surface.muted.color)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .combine)
  }

  private var footer: some View {
    VStack(spacing: 0) {
      Divider().overlay(theme.surface.divider.color)
      HStack(spacing: 10) {
        Spacer(minLength: 0)
        Button("Not now", action: actions.close)
          .buttonStyle(.panelSecondary)
          .keyboardShortcut(.cancelAction)
        Button("Set Up Shortcut", action: actions.open)
          .buttonStyle(.panelPrimary)
          .keyboardShortcut(.defaultAction)
          .accessibilityIdentifier("feature-intro-open-shortcuts")
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 16)
    }
  }
}

/// A desktop at dusk with the carousel over it: the row as `WallpaperCarouselModel.layout` places
/// it, each card a wallpaper of its own colours. Still, and drawn once.
struct WallpaperCarouselIntroPicture: View {
  /// The picture's own colours: wallpapers, the same in every tone and appearance.
  private enum Palette {
    static let skyTop = PanelColor(rgb: 0x161a46)
    static let skyLow = PanelColor(rgb: 0x4b3489)
    static let dim = PanelColor(rgb: 0x000000, alpha: 0.38)
    static let rim = PanelColor(rgb: 0xffffff, alpha: 0.4)
    static let shade = PanelColor(rgb: 0x0b0820, alpha: 0.45)
    static let ink = PanelColor(rgb: 0xffffff)
    static let pill = PanelColor(rgb: 0x000000, alpha: 0.55)
    /// One pair of colours for each card, top to bottom.
    static let cards: [(PanelColor, PanelColor)] = [
      (PanelColor(rgb: 0x2a6f97), PanelColor(rgb: 0x012a4a)), (PanelColor(rgb: 0x52b788), PanelColor(rgb: 0x1b4332)),
      (PanelColor(rgb: 0xf4a261), PanelColor(rgb: 0x9d4b22)), (PanelColor(rgb: 0xe76f9a), PanelColor(rgb: 0x6a2c70)),
      (PanelColor(rgb: 0xffd9a0), PanelColor(rgb: 0xc4669b)), (PanelColor(rgb: 0x8ecae6), PanelColor(rgb: 0x3a5a9c)),
      (PanelColor(rgb: 0xb5179e), PanelColor(rgb: 0x3a0ca3)), (PanelColor(rgb: 0x90be6d), PanelColor(rgb: 0x2d6a4f)),
      (PanelColor(rgb: 0xf9c74f), PanelColor(rgb: 0xb5651d)),
    ]
  }

  var body: some View {
    GeometryReader { proxy in
      let size = proxy.size
      let cards = WallpaperCarouselModel.layout(count: Palette.cards.count, focus: Palette.cards.count / 2, in: size)
      ZStack {
        LinearGradient(colors: [Palette.skyTop.color, Palette.skyLow.color], startPoint: .top, endPoint: .bottom)
        Palette.dim.color
        ForEach(cards) { card in
          let colors = Palette.cards[card.index % Palette.cards.count]
          let outline = WallpaperCarouselSlant(slant: WallpaperCarouselModel.Metrics.slant, cornerRadius: card.isFocused ? 9 : 6)
          LinearGradient(colors: [colors.0.color, colors.1.color], startPoint: .topLeading, endPoint: .bottomTrailing)
            .clipShape(outline)
            .overlay { outline.stroke(Palette.rim.color, lineWidth: 0.75) }
            .overlay(alignment: .bottom) {
              if card.isFocused {
                Capsule().fill(Palette.pill.color)
                  .frame(width: card.width * 0.42, height: 12)
                  .padding(.bottom, 9)
                  .offset(x: -card.lean / 2 + 4)
              }
            }
            .shadow(color: Palette.shade.color, radius: card.isFocused ? 12 : 5, y: card.isFocused ? 6 : 2)
            .frame(width: card.frameSize.width, height: card.frameSize.height)
            .position(card.center)
            .opacity(card.opacity)
            // Over the desktop behind them, the focused card over its neighbours.
            .zIndex(Double(100 - abs(card.offset)))
        }
      }
      .frame(width: size.width, height: size.height)
      .clipped()
    }
  }
}
