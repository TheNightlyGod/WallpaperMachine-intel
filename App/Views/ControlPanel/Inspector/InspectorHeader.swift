import SwiftUI

/// The top of the inspector: the wallpaper's preview, its name and facts, the main actions and its
/// tags.
struct InspectorHeader: View {
  let row: LibraryRow
  /// Whether Apply wallpaper is the inspector's accent action (`InspectorPolicy.primaryAction`).
  let applyIsPrimary: Bool
  /// Apply wallpaper takes the keyboard and VoiceOver focus each time this grows.
  var applyFocusRequests = 0

  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      InspectorArtwork(row: row)
      VStack(alignment: .leading, spacing: 4) {
        // A wallpaper's own title: text, never a catalog key.
        Text(verbatim: row.title)
          .font(.panel(.title))
          .foregroundStyle(theme.surface.text.color)
          .lineLimit(4)
          .frame(maxWidth: .infinity, alignment: .leading)
          .textSelection(.enabled)
          .accessibilityAddTraits(.isHeader)
        Text(verbatim: InspectorWording.meta(for: row))
          .font(.panel(.callout))
          .foregroundStyle(theme.surface.muted.color)
          .frame(maxWidth: .infinity, alignment: .leading)
          .textSelection(.enabled)
        if let resolution = row.resolution {
          LabeledContent("Resolution") {
            Text(verbatim: PanelLocale.shared.catalogString(resolution))
              .textSelection(.enabled)
          }
          .font(.panel(.callout))
          .foregroundStyle(theme.surface.muted.color)
        }
        if let addedAt = row.addedAt {
          LabeledContent("Date added") {
            Text(verbatim: InspectorWording.dateAdded(addedAt))
              .textSelection(.enabled)
          }
          .font(.panel(.callout))
          .foregroundStyle(theme.surface.muted.color)
          .accessibilityIdentifier("inspector.added")
        }
        InspectorUsageRow(wallpaperID: row.id)
        if let rating = row.energy {
          VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: InspectorWording.energyLine(rating))
              .font(.panel(.caption))
              .foregroundStyle(theme.surface.muted.color)
              .frame(maxWidth: .infinity, alignment: .leading)
              .textSelection(.enabled)
            if rating.level == .high, row.isSupported, row.kind == .scene || row.kind == .web {
              let lowerKey = InspectorAction.wallpaperSetting(row.id, "lowerQuality")
              Button {
                controller.launch(lowerKey) {
                  try await controller.lowerWallpaperQuality(for: row.id)
                }
              } label: {
                Label("Lower quality", systemImage: "arrow.down.circle")
              }
              .buttonStyle(.panelCardLink)
              .disabled(controller.isBusy(lowerKey))
              .help(L("Lower this wallpaper’s render scale and scene quality without changing global settings"))
              .accessibilityIdentifier("inspector.lowerQuality")
            }
          }
          .padding(.top, 2)
        }
      }
      InspectorActionRow(row: row, applyIsPrimary: applyIsPrimary, applyFocusRequests: applyFocusRequests)
      if !row.tags.isEmpty {
        TagFlow(spacing: 6) {
          ForEach(Array(row.tags.enumerated()), id: \.offset) { _, tag in
            TagChip(
              text: tag, selection: controller.library.chipSelection(tag),
              onSelect: { controller.library.toggleTagFromInspector(tag, exclude: $0) })
          }
        }
      }
    }
  }
}

/// The selected wallpaper's activation count and active duration. Refreshes once a minute only
/// while the window is visible and this wallpaper is actively accumulating usage time.
private struct InspectorUsageRow: View {
  let wallpaperID: String

  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme
  @Environment(\.panelIsVisible) private var isVisible
  @State private var refreshTick: UInt64 = 0

  private struct RefreshKey: Equatable {
    let visible: Bool
    let wallpaperID: String
    let tracking: Bool
  }

  var body: some View {
    let _ = refreshTick
    let isTracking = controller.isWallpaperTrackingUsage(wallpaperID)
    let usage = controller.wallpaperUsage(for: wallpaperID)
    LabeledContent("Usage") {
      Text(verbatim: InspectorWording.usageLine(usage))
        .textSelection(.enabled)
    }
    .font(.panel(.callout))
    .foregroundStyle(theme.surface.muted.color)
    .accessibilityIdentifier("inspector.usage")
    .task(id: RefreshKey(visible: isVisible, wallpaperID: wallpaperID, tracking: isTracking)) {
      guard isVisible, isTracking else { return }
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(60)) } catch { break }
        guard !Task.isCancelled else { break }
        refreshTick &+= 1
      }
    }
  }
}

/// The wallpaper's own preview file: a still while it loads, then the animation when the file is a
/// GIF, APNG or animated WebP. Only the selected wallpaper's preview ever plays, and only while the
/// window is on screen.
struct InspectorArtwork: View {
  let row: LibraryRow

  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme
  @Environment(\.panelIsVisible) private var isVisible
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var animation: Data?
  @State private var isHoveringArtwork = false
  @State private var isHoveringPreview = false

  var body: some View {
    let offersPreview = InspectorPolicy.offersPreview(
      kind: row.kind, previewAvailable: controller.previewAvailable)
    ZStack {
      ZStack {
        theme.surface.mediaWell.color
        if row.previewFile == nil {
          Image(systemName: "photo")
            .font(.system(size: 30, weight: .light))
            .foregroundStyle(theme.surface.faint.color)
        } else {
          PanelImage(source: row.previewSource, pointSize: 420, contentMode: .fill)
          if animation != nil {
            AnimatedPreview(data: animation, isPlaying: isVisible, contentMode: .fill)
          }
        }
      }
      .accessibilityHidden(true)
    }
    .aspectRatio(16.0 / 10.0, contentMode: .fit)
    .overlay(alignment: .bottomTrailing) {
      if offersPreview {
        previewButton
          .padding(8)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .strokeBorder(theme.surface.divider.color, lineWidth: 0.5)
    }
    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    .onHover { hovering in
      withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
        isHoveringArtwork = hovering
      }
    }
    // Hidden, the request becomes nil and the animation's bytes go; the still stays under it.
    .task(id: isVisible ? row.animationSource : nil) { await loadAnimation() }
  }

  private var previewButton: some View {
    let previewKey = PanelActionCoordinator.key("previewWallpaper", id: row.id)
    let isBusy = controller.isBusy(previewKey)
    let emphasized = isHoveringPreview || isHoveringArtwork
    return Button {
      controller.launch(previewKey) {
        try await controller.previewWithTypedText(row.id)
      }
    } label: {
      Label("Preview", systemImage: "eye")
        .font(.panel(.controlSmall))
        .foregroundStyle(theme.surface.markGlyph.color)
        .lineLimit(1)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
          emphasized ? theme.surface.markFillHover.color : theme.surface.markFill.color,
          in: Capsule())
        .overlay {
          Capsule().strokeBorder(theme.surface.controlRim.color, lineWidth: 0.75)
        }
        .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(isBusy)
    .panelDisabledOpacity(!isBusy)
    .onHover { isHoveringPreview = $0 }
    .help(L("Open a live preview without changing your desktop"))
    .accessibilityLabel(L("Preview wallpaper"))
    .accessibilityIdentifier("inspector.preview")
  }

  private func loadAnimation() async {
    animation = nil
    guard isVisible, let source = row.animationSource else { return }
    // A preview that is a single frame, or too large to animate, keeps its still.
    let data = try? await controller.images.animation(for: source)
    guard !Task.isCancelled else { return }
    animation = data
  }
}

/// A blurred, saturated wash of the wallpaper's still across the top of the inspector, fading out
/// below the preview. It is a still, never the animation: a blurred animation would be redrawn
/// every frame.
struct InspectorWash: View {
  let row: LibraryRow

  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    PanelImage(source: row.coverSource ?? row.previewSource, pointSize: 256, contentMode: .fill)
      .scaleEffect(1.3)
      .blur(radius: 48)
      .saturation(1.6)
      .opacity(colorScheme == .dark ? 0.55 : 0.38)
      .frame(height: 320)
      .clipped()
      .mask {
        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
      }
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

/// Apply, favorite and the menu of everything else.
struct InspectorActionRow: View {
  let row: LibraryRow
  let applyIsPrimary: Bool
  var applyFocusRequests = 0

  @Environment(PanelController.self) private var controller
  @Environment(\.panelTheme) private var theme

  var body: some View {
    let target = controller.targetDisplay
    let offer = ApplyOffer(
      wallpaperID: row.id, shownID: target?.wallpaperID,
      canApply: InspectorPolicy.canActivate(kind: row.kind, target: target),
      targetName: controller.applyTargetName, isBusy: { controller.isBusy($0) })
    let isFavorite = controller.favoriteIDs.contains(row.id)
    let favoriteKey = PanelActionCoordinator.key("favorite", id: row.id)
    HStack(spacing: 8) {
      InspectorApplyButton(
        offer: offer, identifier: "inspector.apply", isPrimary: applyIsPrimary,
        focusRequests: applyFocusRequests)

      Button {
        controller.launch(favoriteKey) { try await controller.toggleFavorite(row.id) }
      } label: {
        Image(systemName: isFavorite ? "heart.fill" : "heart")
      }
      .buttonStyle(
        InspectorIconButtonStyle(activeTint: theme.surface.heart.color, isActive: isFavorite)
      )
      .disabled(controller.isBusy(favoriteKey))
      .help(isFavorite ? L("Remove from favorites") : L("Add to favorites"))
      .accessibilityLabel(isFavorite ? L("Remove from favorites") : L("Add to favorites"))
      .accessibilityIdentifier("inspector.favorite")

      InspectorMoreMenu(row: row)
    }
  }
}

/// **Apply wallpaper**, or **Reapply wallpaper** where the target display already shows it: the
/// button the Installed, Steam Workshop and pixiv inspectors lead with for a wallpaper in the
/// library. `offer` decides which, its label, symbol and help, and when it is enabled;
/// `PanelController.apply(_:)` carries it out.
struct InspectorApplyButton: View {
  let offer: ApplyOffer
  let identifier: String
  /// Drawn as the inspector's accent action, unless staged edits take the accent (Installed only);
  /// then it is the quiet secondary button. The look changes under the same button
  /// (`InspectorActionButtonStyle`), which keeps its keyboard focus, VoiceOver focus and hover.
  var isPrimary = true
  /// The button takes the keyboard and VoiceOver focus each time this grows: the Installed
  /// inspector hands it the focus Apply changes or Revert held when it went away.
  var focusRequests = 0

  @Environment(PanelController.self) private var controller
  @FocusState private var isFocused: Bool
  @AccessibilityFocusState private var isVoiceOverFocused: Bool

  var body: some View {
    Button {
      controller.launch(offer.key) { [controller, offer] in try await controller.apply(offer) }
    } label: {
      Label(offer.title, systemImage: offer.systemImage)
        // The narrowest inspector shrinks the words a little rather than cutting them off.
        .minimumScaleFactor(0.8)
    }
    .buttonStyle(.inspectorAction(isPrimary: isPrimary, size: .regular, expands: true))
    .disabled(!offer.isEnabled)
    .help(offer.help)
    .focused($isFocused)
    .accessibilityFocused($isVoiceOverFocused)
    .accessibilityIdentifier(identifier)
    .onChange(of: focusRequests) {
      isFocused = true
      isVoiceOverFocused = true
    }
  }
}

/// Preview, Show in Finder, Share, Apply to all displays, the playlist, Reinstall, the problem
/// report and the Trash: the items a right click on the wallpaper's tile offers too
/// (`WallpaperActionItems`).
struct InspectorMoreMenu: View {
  let row: LibraryRow

  @Environment(PanelController.self) private var controller

  var body: some View {
    Menu {
      WallpaperActionItems(row: row, placement: .inspector)
    } label: {
      Image(systemName: "ellipsis")
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(InspectorIconButtonStyle())
    .fixedSize()
    .help(L("More actions"))
    .accessibilityLabel(L("More actions"))
    .accessibilityIdentifier("inspector.more")
    // The subscription item's label needs the account's subscriptions, as Discover's tiles do;
    // asked again for another wallpaper or sign-in, which also retries a read that failed.
    .task(id: "\(row.id) \(controller.workshop.steamWebSession?.steamID ?? "")") {
      if InspectorPolicy.isWorkshopID(row.id) { controller.workshopBrowser.readSubscriptionsOnce() }
    }
  }
}
