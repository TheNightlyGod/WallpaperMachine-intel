import Foundation

/// Turns the sources of the two native modes into the scenes each shows on each display, before any
/// file is staged. It asks the bridge for the desktop's scenes and for a wallpaper's scenes, and the
/// playlists for the wallpaper a slot shows now, and fetches each wallpaper once per resolution
/// unless a fetch of it fails; the other mode may then fetch it again. The lock screen shows a
/// wallpaper of its own only on the displays the desktop has a scene on; the screen saver shows one
/// wherever that wallpaper has a scene and, with a choice per display, finds its displays itself.
@MainActor
struct LockScreenSceneResolver {
  /// The modes asked for and their sources, as the service holds them when the resolver asks.
  struct Requests: Equatable {
    var lockScreen = false
    var screenSaver = false
    var lockScreenSources = LockScreenModeSources()
    var screenSaverSources = LockScreenModeSources()

    /// Whether a mode asked for may show the desktop's scenes: the lock screen, or a screen saver
    /// that does not show one wallpaper of its own on every display.
    var mayFollowDesktop: Bool {
      let screenSaverMayFollow = screenSaverSources.allDisplays == .sameAsDesktop || screenSaverSources.usesPerDisplay
      return lockScreen || (screenSaver && screenSaverMayFollow)
    }
  }

  /// A display a mode may show on, the choice in force there, and the desktop's scene on it.
  struct Slot: Equatable {
    var displayID: UInt32
    var displayUUID: String?
    var choice: LockScreenSourceChoice
    var desktop: BridgeLockScreenScene?
  }

  /// What a mode shows of its own.
  enum Plan: Equatable {
    /// Nothing: it follows the desktop on every display it may show on.
    case followsDesktop
    /// The scenes of its choice for every display, only on the given displays or, when there are
    /// none, wherever that choice has a scene.
    case allDisplays(LockScreenSourceChoice, on: Set<UInt32>?)
    /// On each slot, the desktop's scene where the slot follows the desktop, else the scene its
    /// choice has on the slot's display.
    case perDisplay([Slot])
  }

  let desktopScenes: () async throws -> [BridgeLockScreenScene]
  let wallpaperScenes: (String) async throws -> [BridgeLockScreenScene]
  let playlists: LockScreenPlaylistResolver?
  let displayUUID: (UInt32) -> String?
  let onlineDisplayIDs: (() -> [UInt32])?

  /// The scenes the modes `requests` asks for show. `requests` is read before the desktop's scenes
  /// load, for whether a mode may follow the desktop; after they load or fail to, for the modes a
  /// failure belongs to, whether the lock screen is still asked for, and its sources; when the
  /// screen saver starts, for whether it is asked for and its sources; once the screen saver has
  /// found its displays, for each display's choice; and after both modes, for whether the lock
  /// screen still shows. Each mode takes its choices once, before it asks the playlists and fetches
  /// the wallpapers it shows, and keeps them through those fetches. The desktop's own scenes are
  /// dropped when the screen saver shows scenes of its own and the lock screen shows nothing. Only a
  /// cancellation is thrown: any other failure is the failing mode's error, and the scenes that mode
  /// found before it are kept.
  func resolve(_ requests: () -> Requests) async throws -> LockScreenSceneResolution {
    var pass = Pass(resolver: self)
    let desktop = try await pass.desktop(requests)
    if requests().lockScreen, pass.resolution.lockScreenError == nil {
      try await pass.lockScreen(requests().lockScreenSources, desktop: desktop)
    }
    if requests().screenSaver {
      try await pass.screenSaver(requests, desktop: desktop)
    }
    let lockScreenShown = requests().lockScreen && pass.resolution.lockScreenError == nil
    if !lockScreenShown, pass.resolution.screenSaverIsIndependent {
      pass.resolution.scenes.removeAll { $0.content == .desktop }
    }
    return pass.resolution
  }

  /// A slot for each display, in order: the display's UUID, the choice `sources` puts in force
  /// there, and the desktop's scene on it.
  func slots(
    _ displays: [(id: UInt32, desktop: BridgeLockScreenScene?)], sources: LockScreenModeSources
  ) -> [Slot] {
    displays.map { display in
      let uuid = displayUUID(display.id)
      return Slot(
        displayID: display.id, displayUUID: uuid, choice: sources.effectiveChoice(for: uuid), desktop: display.desktop)
    }
  }

  /// What the lock screen shows of its own on `slots`, one for each scene of the desktop: nothing
  /// when each follows the desktop, else its choice for every display, only on the desktop's
  /// displays, or the choice in force on each slot.
  static func lockScreenPlan(_ slots: [Slot], sources: LockScreenModeSources) -> Plan {
    guard slots.contains(where: { $0.choice != .sameAsDesktop }) else { return .followsDesktop }
    guard sources.usesPerDisplay else { return .allDisplays(sources.allDisplays, on: Set(slots.map(\.displayID))) }
    return .perDisplay(slots)
  }

  /// What the screen saver shows of its own: with one choice for every display, that choice's
  /// scenes wherever they are, whatever the desktop shows; with a choice per display, the choice in
  /// force on each of the slots `slots` finds, which is asked for only then. Nothing where it
  /// follows the desktop everywhere.
  static func screenSaverPlan(
    _ sources: LockScreenModeSources, slots: () async throws -> [Slot]
  ) async rethrows -> Plan {
    guard sources.usesPerDisplay else {
      return sources.allDisplays == .sameAsDesktop ? .followsDesktop : .allDisplays(sources.allDisplays, on: nil)
    }
    let slots = try await slots()
    return slots.contains { $0.choice != .sameAsDesktop } ? .perDisplay(slots) : .followsDesktop
  }

  /// The displays a screen saver with a choice per display may show on, each once: the desktop's,
  /// then each online display; with no list of online displays and no desktop display, the displays
  /// its own wallpapers have scenes on, which `probe` finds and is asked for only then.
  static func screenSaverDisplays(
    desktop: [UInt32], online: [UInt32]?, probe: () async throws -> [UInt32]
  ) async rethrows -> [UInt32] {
    var displays = desktop + (online ?? [])
    if displays.isEmpty, online == nil { displays = try await probe() }
    var seen = Set<UInt32>()
    return displays.filter { seen.insert($0).inserted }
  }

  /// The wallpaper `choice` shows now in the playlist slot `scope` of the lock screen or the screen
  /// saver, without advancing a playlist; none for the desktop.
  func wallpaperID(for choice: LockScreenSourceChoice, lockScreen: Bool, scope: String) async throws -> String? {
    switch choice {
    case .sameAsDesktop:
      return nil
    case .wallpaper(let id):
      return id
    case .playlist(let planID):
      guard let playlists else {
        throw LockScreenWallpaperFailure(
          message: String(localized: "Saved playlist selection is unavailable.")
        )
      }
      return try await playlists.resolveWallpaperID(
        planID: planID, lockScreen: lockScreen, scope: scope, advance: false)
    }
  }

  /// One resolution: what it has found so far, and each wallpaper's scenes after a successful fetch.
  @MainActor
  private struct Pass {
    let resolver: LockScreenSceneResolver
    var resolution = LockScreenSceneResolution()
    var fetched: [String: [BridgeLockScreenScene]] = [:]

    /// The desktop's scenes, fetched only when a mode asked for may follow the desktop. A failure
    /// to fetch them is the lock screen's, and the screen saver's only where it follows the desktop
    /// on every display.
    mutating func desktop(_ requests: () -> Requests) async throws -> [BridgeLockScreenScene] {
      guard requests().mayFollowDesktop else { return [] }
      do {
        let desktop = try await resolver.desktopScenes()
        resolution.scenes = desktop.map { (.desktop, $0) }
        return desktop
      } catch is CancellationError { throw CancellationError() } catch {
        let asked = requests()
        if asked.lockScreen { resolution.lockScreenError = error.localizedDescription }
        if asked.screenSaver, asked.screenSaverSources.alwaysFollowsDesktop {
          resolution.screenSaverError = error.localizedDescription
        }
        return []
      }
    }

    /// The lock screen's own scenes, on the displays the desktop has a scene on.
    mutating func lockScreen(_ sources: LockScreenModeSources, desktop: [BridgeLockScreenScene]) async throws {
      let slots = resolver.slots(desktop.map { ($0.displayId, $0) }, sources: sources)
      let plan = LockScreenSceneResolver.lockScreenPlan(slots, sources: sources)
      resolution.lockScreenIsIndependent = plan != .followsDesktop
      do { try await show(plan, as: .lockScreen) }
      catch is CancellationError { throw CancellationError() }
      catch { resolution.lockScreenError = error.localizedDescription }
    }

    /// The screen saver's own scenes, wherever its wallpapers have a scene.
    mutating func screenSaver(_ requests: () -> Requests, desktop: [BridgeLockScreenScene]) async throws {
      do {
        let plan = try await LockScreenSceneResolver.screenSaverPlan(requests().screenSaverSources) {
          try await screenSaverSlots(requests, desktop: desktop)
        }
        resolution.screenSaverIsIndependent = plan != .followsDesktop
        try await show(plan, as: .screenSaver)
      } catch is CancellationError { throw CancellationError() }
      catch { resolution.screenSaverError = error.localizedDescription }
    }

    /// The screen saver's slots with a choice per display: the displays it finds, each with the
    /// choice its sources put in force there once those displays are found.
    mutating func screenSaverSlots(
      _ requests: () -> Requests, desktop: [BridgeLockScreenScene]
    ) async throws -> [Slot] {
      let sources = requests().screenSaverSources
      let displays = try await LockScreenSceneResolver.screenSaverDisplays(
        desktop: desktop.map(\.displayId), online: resolver.onlineDisplayIDs?()
      ) { try await probe(sources) }
      return resolver.slots(
        displays.map { id in (id, desktop.first { $0.displayId == id }) }, sources: requests().screenSaverSources)
    }

    /// The displays the wallpapers of the screen saver's own choices have scenes on: its choice for
    /// every display first, then each display's own in the order of their UUIDs.
    mutating func probe(_ sources: LockScreenModeSources) async throws -> [UInt32] {
      let choices = [("all", sources.allDisplays)]
        + sources.perDisplay.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
      var displays: [UInt32] = []
      for (scope, choice) in choices where choice != .sameAsDesktop {
        displays += try await scenes(of: choice, as: .screenSaver, scope: scope).map(\.displayId)
      }
      return displays
    }

    /// Adds the scenes `plan` shows as `content`.
    mutating func show(_ plan: Plan, as content: LockScreenContent) async throws {
      switch plan {
      case .followsDesktop:
        return
      case .allDisplays(let choice, let displays):
        let scenes = try await scenes(of: choice, as: content, scope: "all")
        resolution.scenes += scenes.filter { displays?.contains($0.displayId) ?? true }.map { (content, $0) }
      case .perDisplay(let slots):
        for slot in slots {
          guard let scene = try await scene(on: slot, as: content) else { continue }
          resolution.scenes.append((content, scene))
        }
      }
    }

    /// The scene `slot` shows: the desktop's where it follows the desktop, else the first scene its
    /// choice has on the slot's display, if any.
    mutating func scene(on slot: Slot, as content: LockScreenContent) async throws -> BridgeLockScreenScene? {
      guard slot.choice != .sameAsDesktop else { return slot.desktop }
      let scope = slot.displayUUID ?? String(slot.displayID)
      return try await scenes(of: slot.choice, as: content, scope: scope).first { $0.displayId == slot.displayID }
    }

    /// The scenes of the wallpaper `choice` shows in `content`'s playlist slot `scope`, fetched once
    /// per resolution unless a fetch of them fails; none for the desktop.
    mutating func scenes(
      of choice: LockScreenSourceChoice, as content: LockScreenContent, scope: String
    ) async throws -> [BridgeLockScreenScene] {
      let wallpaperID = try await resolver.wallpaperID(for: choice, lockScreen: content == .lockScreen, scope: scope)
      guard let wallpaperID else { return [] }
      if let scenes = fetched[wallpaperID] { return scenes }
      let scenes = try await resolver.wallpaperScenes(wallpaperID)
      fetched[wallpaperID] = scenes
      return scenes
    }
  }
}
