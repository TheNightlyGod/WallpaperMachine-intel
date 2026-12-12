import Foundation

/// Background rendering of wallpaper stills as Settings › Library & Steam shows it.
struct StillRenderingRow: Equatable, Sendable {
  /// The user allowed it.
  var isOn: Bool
  /// How far it is and what it waits for, in the panel's language; nil while it is off.
  var status: String?
  /// There are wallpapers left, so pausing and resuming mean something.
  var offersPause: Bool
  var isPaused: Bool
}

extension WallpaperStillBaker.Status {
  /// How far the rendering is and what it waits for, as one line in the panel's language. Nil
  /// while the user has not allowed it.
  @MainActor
  var summary: String? {
    guard consent == .allowed else { return nil }
    guard total > 0 else { return L("No wallpapers to render.") }
    guard remaining > 0 else {
      // Finished says nothing of how each one went: a wallpaper that gave no picture keeps its preview.
      return postponed > 0
        ? L("Rendering finished for now: \(postponed) of \(total) wallpapers wait for the next launch.")
        : L("Rendering finished for all \(total) wallpapers.")
    }
    if isPaused { return L("Paused: \(done) of \(total) wallpapers done.") }
    switch hold {
    case .battery: return L("Waiting for mains power: \(done) of \(total) wallpapers done.")
    case .lowPowerMode: return L("Waiting for Low Power Mode to end: \(done) of \(total) wallpapers done.")
    case .heat: return L("Waiting for the Mac to cool down: \(done) of \(total) wallpapers done.")
    case .wallpapersPaused: return L("Waiting for wallpapers to play again: \(done) of \(total) wallpapers done.")
    case .unattended, nil: return L("Rendering: \(done) of \(total) wallpapers done.")
    }
  }
}

extension PanelController {
  // MARK: Derived state

  /// The row's state, or nil where nothing renders stills.
  var stillRenderingRow: StillRenderingRow? {
    guard let status = stillRendering?.status else { return nil }
    let isOn = status.consent == .allowed
    return StillRenderingRow(
      isOn: isOn, status: status.summary, offersPause: isOn && status.remaining > 0, isPaused: status.isPaused)
  }

  // MARK: Actions

  /// `stillRendering`: allows or declines rendering a still of each wallpaper in the background.
  /// Turning it on starts it when nothing holds it and takes a pause off; turning it off stops it
  /// and keeps the stills already made.
  func setStillRendering(_ on: Bool) async throws {
    guard let stillRendering else { return }
    try await run(.immediate) { stillRendering.setConsent(on ? .allowed : .declined) }
  }

  /// `stillRenderingPause`: pauses the rendering until it is resumed, across launches.
  func setStillRenderingPaused(_ paused: Bool) async throws {
    guard let stillRendering else { return }
    try await run(.immediate) { stillRendering.setPaused(paused) }
  }
}
