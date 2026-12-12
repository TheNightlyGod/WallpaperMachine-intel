import AppKit
import Observation
import XCTest

@testable import WallpaperMachine

/// The menu bar panel's controller over a fixture source: what its buttons ask the app to do, that
/// it follows the stores only while it is open, and the Settings choice of what a click opens; and
/// that the sound edits the app makes for it leave an open inspector on its own wallpaper.
@MainActor
final class StatusPanelControllerTests: PanelTestCase {
  typealias Command = StatusPanelModel.Command

  // MARK: Fixtures

  /// Answers the panel with an observable input and records what the panel asks for.
  @MainActor
  @Observable
  final class Source: StatusPanelSource {
    var input: StatusPanelModel.Input
    @ObservationIgnored var reads = 0
    @ObservationIgnored var performed: [Command] = []
    @ObservationIgnored var volumes: [String: StatusPanelModel.Volume] = [:]
    /// How each wallpaper is drawn, by wallpaper and then display id; read with its volume.
    @ObservationIgnored var scaling: [String: [String: StatusPanelModel.Scaling]] = [:]
    @ObservationIgnored var nextOptionsReadGate: AsyncGate?
    @ObservationIgnored var optionsReadGates: [String: AsyncGate] = [:]
    @ObservationIgnored var optionsReads: [String] = []
    @ObservationIgnored var failure: Error?
    @ObservationIgnored var log: [String] = []
    @ObservationIgnored var playlistFixture: PanelFixture?
    @ObservationIgnored var energy: MenuBarEnergyMeter?

    init(_ input: StatusPanelModel.Input) { self.input = input }

    func statusPanelInput() -> StatusPanelModel.Input {
      reads += 1
      return input
    }

    func performStatusPanel(_ command: Command) async throws {
      performed.append(command)
      log.append("perform")
      if let failure { throw failure }
      switch command {
      case .playlist(let action, let display):
        if let fixture = playlistFixture {
          try await action.perform(on: display, bridge: fixture.store, playlists: fixture.playlists,
                                   collections: fixture.collections, automations: fixture.automations)
        }
      case .setVolume(let id, let fraction): volumes[id]?.volume = fraction
      case .setScalingMode(let id, let display, let mode): scaling[id]?[display]?.mode = mode
      case .setScalingFactor(let id, let display, let factor): scaling[id]?[display]?.factor = factor
      default: break
      }
    }

    func statusPanelOptions(of wallpaperID: String) async throws -> StatusPanelModel.Options {
      optionsReads.append(wallpaperID)
      guard let volume = volumes[wallpaperID] else { throw CancellationError() }
      // Sampled before any wait, so a read that waits returns what was saved when it started.
      let options = StatusPanelModel.Options(volume: volume, scaling: scaling[wallpaperID] ?? [:])
      if let gate = optionsReadGates.removeValue(forKey: wallpaperID) {
        await gate.wait()
      } else if let gate = nextOptionsReadGate {
        nextOptionsReadGate = nil
        await gate.wait()
      }
      return options
    }

    var statusPanelEnergy: MenuBarEnergyMeter? { energy }
  }

  private static let library = (1...20).map { "w\($0)" }

  private func display(_ id: String, shows wallpaper: String?, recent: [String] = []) -> StatusMenuModel.Display {
    .init(id: id, title: "Display \(id)", wallpaperID: wallpaper, canPrevious: true, canNext: true,
          canRandom: true, recent: recent.map { .init(id: $0, title: "Wallpaper \($0)") })
  }

  private func input(
    displays: [StatusMenuModel.Display]? = nil, muted: Bool = false, revision: UInt64 = 1
  ) -> StatusPanelModel.Input {
    StatusPanelModel.Input(
      menu: .init(playbackIsCurrent: true, hasActiveWallpapers: true, paused: false, wallpapersMuted: muted,
                  displays: displays ?? [display("primary", shows: "w1"), display("2", shows: "w2")],
                  canLockScreen: true),
      library: Self.library.map {
        .init(id: $0, title: "Wallpaper \($0)", kind: .video, previewFile: nil, isPlayable: true)
      },
      targetDisplayID: "primary", snapshotRevision: revision)
  }

  private func makeController(
    _ source: Source, previousStrip: [String] = [], center: NotificationCenter = NotificationCenter(),
    dismiss: @escaping @MainActor () -> Void = {}
  ) -> StatusPanelController {
    let controller = StatusPanelController(
      source: source, previousStrip: previousStrip, center: center,
      random: PlaylistPlannerTests.SplitMix(state: 5), dismiss: dismiss)
    // The controller holds its source weakly, as it does the app; the test keeps it to the end.
    addTeardownBlock { @MainActor in
      controller.stop()
      withExtendedLifetime(source) {}
    }
    return controller
  }

  private func waitUntil(
    _ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
      guard ContinuousClock.now < deadline else {
        XCTFail("Timed out waiting until \(what)", file: file, line: line)
        return
      }
      try await Task.sleep(for: .milliseconds(2))
    }
  }

  // MARK: Commands

  func testSavedPlaylistsAndPlaybackControlsAffectOnlyTheChosenDisplay() async throws {
    let fixture = try makeController()
    addTeardownBlock { @MainActor in await fixture.shutdown() }
    fixture.store.settingsSnapshot.displays.append(OrganizationFixtures.display("2"))
    var manual = DisplayPlaylist()
    manual.mode = .rotate
    manual.source = .list
    manual.wallpaperIDs = ["w2", "w1"]
    var smart = manual
    smart.source = .smart
    smart.smartQuery = SmartPlaylistQuery(requiredTags: ["forest"])
    var schedule = DisplayPlaylist()
    schedule.mode = .dayNight
    schedule.dayWallpaperID = "w1"
    schedule.nightWallpaperID = "w2"
    for (name, playlist) in [("List", manual), ("Smart", smart), ("Schedule", schedule)] {
      try fixture.playlists.savePlan(name: name, playlist: playlist)
    }
    fixture.playlists.resumeHandler = { fixture.playlists.setHold(nil, on: $0) }
    defer { fixture.playlists.resumeHandler = nil }
    let source = Source(input())
    source.playlistFixture = fixture
    source.input.savedPlaylists = fixture.playlists.plans
    let controller = makeController(source)
    controller.start()
    controller.chooseDisplay("2")
    let display = try XCTUnwrap(controller.panel.displayID)
    XCTAssertNil(controller.panel.playlist)
    XCTAssertEqual(controller.panel.savedPlaylists.count, 3)
    for plan in controller.panel.savedPlaylists {
      try await controller.controlPlaylist(.apply(plan: plan.id), on: display)
      var expected = plan.playlist
      expected.planID = plan.id
      XCTAssertEqual(fixture.controller.playlistState(for: "2").playlist, expected)
      try await controller.controlPlaylist(.pause, on: display)
      XCTAssertEqual(fixture.controller.playlistState(for: "2").hold, .userPaused)
      try await controller.controlPlaylist(.resume, on: display)
      XCTAssertNil(fixture.controller.playlistState(for: "2").hold)
      XCTAssertEqual(fixture.playlists.playlist(for: "2"), expected)
    }
    try await controller.controlPlaylist(.stop, on: display)
    XCTAssertEqual(fixture.playlists.playlist(for: "2").mode, .off)
    XCTAssertNil(fixture.playlists.playlists["primary"])
    XCTAssertNil(fixture.playlists.holds["primary"])
  }

  func testPausingPlaylistDoesNotMarkManualChoiceWhileApplyAndStopDo() async throws {
    let fixture = try makeController()
    addTeardownBlock { @MainActor in await fixture.shutdown() }
    var manualChoices: [String] = []
    fixture.automations.manualChoice = { manualChoices.append($0) }
    var manual = DisplayPlaylist()
    manual.mode = .rotate
    manual.source = .list
    manual.wallpaperIDs = ["w1", "w2"]
    let plan = try fixture.playlists.savePlan(name: "Focus Plan", playlist: manual)

    try await PlaylistPlaybackAction.apply(plan: plan.id).perform(
      on: "primary", bridge: fixture.store, playlists: fixture.playlists,
      collections: fixture.collections, automations: fixture.automations)
    XCTAssertEqual(manualChoices, ["primary"])

    try await PlaylistPlaybackAction.pause.perform(
      on: "primary", bridge: fixture.store, playlists: fixture.playlists,
      collections: fixture.collections, automations: fixture.automations)
    XCTAssertEqual(fixture.playlists.holds["primary"], .userPaused)
    XCTAssertEqual(manualChoices, ["primary"], "Pause must not pin a temporary Focus wallpaper")

    try await PlaylistPlaybackAction.stop.perform(
      on: "primary", bridge: fixture.store, playlists: fixture.playlists,
      collections: fixture.collections, automations: fixture.automations)
    XCTAssertEqual(manualChoices, ["primary", "primary"])
  }

  func testTheButtonsAskForTheMenusOwnCommandsOnTheChosenDisplay() async throws {
    let source = Source(input())
    let controller = makeController(source)
    controller.start()
    XCTAssertEqual(controller.panel.displayID, "primary", "The panel starts on the control panel's target display")

    controller.chooseDisplay("2")
    try await controller.previous()
    try await controller.next()
    try await controller.randomWallpaper()
    try await controller.apply("w7")
    try await controller.togglePlayback()

    XCTAssertEqual(source.performed, [
      .menu(.previous(display: "2")), .menu(.next(display: "2")), .menu(.random(display: "2")),
      .menu(.apply(wallpaper: "w7", display: "2")), .menu(.playPause),
    ])
    // The display's submenu offers the same commands, which reach the same automation path.
    let submenu = StatusMenuModel.entries(for: source.input.menu).compactMap { entry -> [StatusMenuModel.Entry]? in
      if case .submenu(let title, let entries) = entry, title == "Display 2" { return entries }
      return nil
    }.first ?? []
    let offered = submenu.compactMap { entry -> StatusMenuModel.Command? in
      if case .command(let command, _, _) = entry { return command }
      return nil
    }
    for command in [StatusMenuModel.Command.previous(display: "2"), .next(display: "2"), .random(display: "2")] {
      XCTAssertTrue(offered.contains(command), "The menu's submenu for the display offers \(command) too")
    }
    XCTAssertEqual(StatusMenuModel.Command.next(display: "2").automation, .next(display: "2"))
  }

  func testTheHeartAndTheSoundActOnTheShownWallpaper() async throws {
    let source = Source(input())
    let controller = makeController(source)
    controller.start()

    try await controller.toggleFavorite()
    try await controller.setVolume(0.25, for: "w1")
    try await controller.setMuted(true)
    try await controller.setWallpapersMuted(true)
    try await controller.setWallpapersMuted(false)

    XCTAssertEqual(source.performed, [
      .toggleFavorite(wallpaper: "w1"), .setVolume(wallpaper: "w1", volume: 0.25),
      .setMuted(wallpaper: "w1", muted: true), .setWallpapersMuted(true), .setWallpapersMuted(false),
    ])
  }

  func testAnEmptyDisplayRefusesTheHeartAndTheVolume() async throws {
    let source = Source(input(displays: [display("primary", shows: nil)]))
    let controller = makeController(source)
    controller.start()

    do {
      try await controller.toggleFavorite()
      XCTFail("There is no wallpaper to favorite")
    } catch {}
    XCTAssertEqual(source.performed, [])
    XCTAssertNil(controller.volume)
  }

  func testWindowActionsCloseThePanelBeforeTheyAct() async throws {
    let source = Source(input())
    let controller = makeController(source) { source.log.append("dismiss") }
    controller.start()
    controller.chooseDisplay("2")

    await controller.openControlPanel().value
    await controller.openSettings().value
    await controller.quit().value

    XCTAssertEqual(source.log, ["dismiss", "perform", "dismiss", "perform", "dismiss", "perform"])
    XCTAssertEqual(source.performed, [.menu(.openInPanel(display: "2")), .openSettings, .quit],
                   "The control panel opens with the panel's display as its target")
  }

  func testOpeningWallpaperInInspectorClosesPopoverAndTargetsShownWallpaper() async throws {
    let source = Source(input())
    let controller = makeController(source) { source.log.append("dismiss") }
    controller.start()
    controller.chooseDisplay("2")

    let task = try XCTUnwrap(controller.openWallpaperInInspector())
    await task.value
    XCTAssertEqual(source.log, ["dismiss", "perform"])
    XCTAssertEqual(source.performed, [.openWallpaperInInspector(wallpaper: "w2", display: "2")])

    // An empty display has no wallpaper to inspect and leaves the popover alone.
    let emptySource = Source(input(displays: [display("primary", shows: nil)]))
    let emptyController = makeController(emptySource) { emptySource.log.append("dismiss") }
    emptyController.start()
    XCTAssertNil(emptyController.openWallpaperInInspector())
    XCTAssertTrue(emptySource.log.isEmpty)
    XCTAssertTrue(emptySource.performed.isEmpty)
  }

  func testPopoverMaxContentHeightUsesScreenVisibleFrameWithFloorAndFallback() {
    XCTAssertEqual(
      StatusPanelPopover.maxContentHeight(for: nil), StatusPanelPopover.defaultMaxHeight)
    XCTAssertEqual(
      StatusPanelPopover.maxContentHeight(for: NSRect(x: 0, y: 0, width: 1280, height: 0)),
      StatusPanelPopover.defaultMaxHeight)
    XCTAssertEqual(
      StatusPanelPopover.maxContentHeight(for: NSRect(x: 0, y: 50, width: 1280, height: 700)),
      700 - StatusPanelPopover.verticalMargin)
    XCTAssertEqual(
      StatusPanelPopover.maxContentHeight(for: NSRect(x: 0, y: 70, width: 1512, height: 875)),
      875 - StatusPanelPopover.verticalMargin)
    XCTAssertEqual(
      StatusPanelPopover.maxContentHeight(for: NSRect(x: 0, y: 0, width: 800, height: 300)),
      StatusPanelPopover.minimumMaxHeight,
      "Even a tiny visible frame never collapses the popover below its usable floor")
  }

  func testRevealingWallpaperFromNavigationSelectsItAndOpensInspectorOnce() async throws {
    try await withApplyingPanel { panel, _, _ in
      let shell = panel.controller.shell
      shell.windowWidthChanged(.compact)
      shell.setFiltersShown(true)
      XCTAssertFalse(shell.isInspectorShown, "Compact windows start with the inspector closed")
      XCTAssertTrue(shell.areFiltersShown)

      await shell.open(.settings).value
      panel.navigation.revealWallpaper("c")
      let task = try XCTUnwrap(shell.adoptWallpaperReveal())
      await task.value

      XCTAssertEqual(shell.selection, .wallpaper)
      XCTAssertEqual(panel.controller.selectedWallpaperID, "c")
      XCTAssertTrue(shell.isInspectorShown, "Revealing from the menu bar opens the inspector")
      XCTAssertFalse(shell.areFiltersShown, "In compact mode opening the inspector closes Filters")
      XCTAssertNil(shell.adoptWallpaperReveal(), "The same reveal is not repeated")

      let reopened = panel.buildController()
      XCTAssertNil(reopened.shell.adoptWallpaperReveal(), "A handled reveal is not repeated on reopen")
      withExtendedLifetime(reopened) {}

      panel.navigation.revealWallpaper("b")
      let second = try XCTUnwrap(shell.adoptWallpaperReveal())
      await second.value
      XCTAssertEqual(panel.controller.selectedWallpaperID, "b", "A fresh reveal selects the new wallpaper")
    }
  }

  func testQuitWithoutARendererLetsShutdownRunAfterThePanelCloses() async throws {
    try await withPanel { _ in
      final class Shutdown { var finished = false }
      let shutdown = Shutdown()
      let terminated = expectation(description: "the quit wait finished")
      var dismissed = false
      var teardown: Task<Void, Never>?
      let app = AppDelegate(terminateApplication: {
        XCTAssertTrue(dismissed)
        // AppKit's terminateLater waits in a nested run loop for the asynchronous teardown.
        // Bound that wait here so a regression fails instead of hanging the test host.
        teardown = Task { @MainActor in
          await Task.yield()
          shutdown.finished = true
        }
        let deadline = Date().addingTimeInterval(2)
        while !shutdown.finished, Date() < deadline {
          _ = RunLoop.main.run(mode: .default, before: deadline)
        }
        XCTAssertTrue(shutdown.finished, "Quit must let main-actor cleanup run while it waits")
        terminated.fulfill()
      })
      XCTAssertNil(app.store, "Quit must work before the renderer is available")
      let controller = StatusPanelController(source: app, dismiss: { dismissed = true })

      await controller.quit().value
      await fulfillment(of: [terminated], timeout: 5)
      await teardown?.value
    }
  }

  func testAFailureShowsUntilAnActionSucceeds() async throws {
    let source = Source(input())
    let controller = makeController(source)
    controller.start()

    source.failure = AutomationError(message: "Nope")
    await controller.launch(controller.key("next")) { try await controller.next() }.value
    XCTAssertEqual(controller.failure, "Nope")

    source.failure = nil
    await controller.launch(controller.key("next")) { try await controller.next() }.value
    XCTAssertNil(controller.failure)
  }

  func testUpdateNoticeFollowsTheStoreAndOpensUpdatesAfterDismissal() async throws {
    let source = Source(input())
    let controller = makeController(source, dismiss: { source.log.append("dismiss") })
    controller.start()
    let updater = SoftwareUpdateStatus()
    updater.isAvailable = true
    XCTAssertNil(AppUpdateNotice(status: updater))
    XCTAssertNil(controller.openUpdates(), "without a waiting update the popover stays open")
    updater.waitingVersion = "2.0.0"
    source.input.update = AppUpdateNotice(status: updater)
    try await waitUntil("update is visible") { controller.panel.update?.version == "2.0.0" }
    XCTAssertNil(controller.openUpdates(), "the waiting version stays visible but cannot be shown while busy")
    XCTAssertTrue(source.performed.isEmpty)
    updater.canCheck = true
    source.input.update = AppUpdateNotice(status: updater)
    try await waitUntil("update can be shown") { controller.panel.update?.canCheck == true }
    let action = try XCTUnwrap(controller.openUpdates())
    await action.value
    XCTAssertEqual(source.performed.last, .openUpdates)
    XCTAssertEqual(source.log.suffix(2), ["dismiss", "perform"])
    controller.stop()
    let reads = source.reads
    source.input.update = nil
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(source.reads, reads)
  }

  // MARK: Following the stores while open

  func testNothingIsReadBeforeThePanelOpensOrAfterItCloses() async throws {
    let center = NotificationCenter()
    let source = Source(input())
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.5, muted: false)
    let controller = makeController(source, center: center)
    XCTAssertEqual(source.reads, 0, "A panel that is not open reads nothing")

    controller.start()
    XCTAssertEqual(source.reads, 1)

    source.input = input(displays: [display("primary", shows: "w3"), display("2", shows: "w2")])
    try await waitUntil("the panel follows the store") { controller.panel.wallpaper?.id == "w3" }

    let reads = source.reads
    center.post(name: PlaybackPreferences.didChangeNotification, object: nil)
    try await waitUntil("a preference change is read") { source.reads > reads }

    let playlistReads = source.reads
    center.post(name: PlaylistStore.didChangeNotification, object: nil)
    try await waitUntil("a playlist change is read") { source.reads > playlistReads }

    let collectionReads = source.reads
    center.post(name: WallpaperCollectionStore.didChangeNotification, object: nil)
    try await waitUntil("a collection change is read") { source.reads > collectionReads }

    controller.stop()
    let closed = source.reads
    source.input = input(displays: [display("primary", shows: "w4"), display("2", shows: "w2")])
    for name in StatusPanelController.notifications { center.post(name: name, object: nil) }
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(source.reads, closed, "A closed panel neither observes the stores nor hears the preferences")
    XCTAssertEqual(controller.panel.wallpaper?.id, "w3")
  }

  func testTheVolumeIsReadForTheShownWallpaperAgainAfterEachSnapshot() async throws {
    let source = Source(input(displays: [display("primary", shows: "w1")], revision: 1))
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.4, muted: false)
    let controller = makeController(source)
    controller.start()
    await controller.settled()
    XCTAssertEqual(controller.volume?.volume, 0.4)

    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.7, muted: true)
    source.input = input(displays: [display("primary", shows: "w1")], revision: 2)
    try await waitUntil("the new snapshot's volume is shown") { controller.volume?.volume == 0.7 }
    XCTAssertEqual(controller.volume?.muted, true)
    XCTAssertEqual(source.optionsReads, ["w1", "w1"], "Read once per snapshot, not on every refresh")
  }

  func testOtherDisplaysPrefetchVolumeAfterTheSelectedDisplayAndShareSameWallpaper() async throws {
    let source = Source(
      input(displays: [
        display("primary", shows: "w1"),
        display("2", shows: "w2"),
        display("3", shows: "w2"),
        display("4", shows: "w3"),
      ]))
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.3, muted: false)
    source.volumes["w2"] = .init(wallpaperID: "w2", volume: 0.8, muted: true)
    source.volumes["w3"] = .init(wallpaperID: "w3", volume: 0.5, muted: false)
    let gateW1 = AsyncGate()
    defer { gateW1.open() }
    source.optionsReadGates["w1"] = gateW1

    let controller = makeController(source)
    controller.start()
    try await waitUntil("selected display starts reading first") { gateW1.waitingCount == 1 }
    for _ in 0..<5 { await Task.yield() }
    XCTAssertEqual(source.optionsReads, ["w1"], "Other displays wait until the selected display finishes")

    gateW1.open()
    await controller.settled()
    XCTAssertEqual(
      source.optionsReads, ["w1", "w2", "w3"],
      "Other displays prefetch once per distinct wallpaper, sharing reads for identical wallpapers")

    // Switching to Display 2 for the first time shows its saved volume immediately without re-reading.
    controller.chooseDisplay("2")
    XCTAssertEqual(controller.volume, source.volumes["w2"])
    controller.chooseDisplay("3")
    XCTAssertEqual(controller.volume, source.volumes["w2"])
    controller.chooseDisplay("4")
    XCTAssertEqual(controller.volume, source.volumes["w3"])
    await controller.settled()
    XCTAssertEqual(source.optionsReads, ["w1", "w2", "w3"], "Switching within a snapshot reuses prefetched volumes")

    // On a new snapshot, the cached volume stays visible until the refreshed read lands.
    let previous = source.volumes["w2"]
    source.volumes["w2"]?.volume = 0.6
    source.input = input(
      displays: [
        display("primary", shows: "w1"),
        display("2", shows: "w2"),
        display("3", shows: "w2"),
        display("4", shows: "w3"),
      ],
      revision: 2)
    controller.chooseDisplay("2")
    XCTAssertEqual(controller.volume, previous)
    await controller.settled()
    XCTAssertEqual(controller.volume, source.volumes["w2"])
  }

  func testSwitchingToAnotherDisplayReusesItsInFlightPrefetchRead() async throws {
    let source = Source(input())
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.3, muted: false)
    source.volumes["w2"] = .init(wallpaperID: "w2", volume: 0.75, muted: false)
    let gateW2 = AsyncGate()
    defer { gateW2.open() }
    source.optionsReadGates["w2"] = gateW2

    let controller = makeController(source)
    controller.start()
    try await waitUntil("prefetch for display 2 is in flight") { gateW2.waitingCount == 1 }
    XCTAssertEqual(source.optionsReads, ["w1", "w2"])

    controller.chooseDisplay("2")
    XCTAssertNil(controller.volume)
    for _ in 0..<5 { await Task.yield() }
    XCTAssertEqual(source.optionsReads, ["w1", "w2"], "Switching reuses the in-flight prefetch without duplicating it")

    gateW2.open()
    await controller.settled()
    XCTAssertEqual(controller.volume, source.volumes["w2"])
  }

  func testSwitchingBeforeSelectedDisplayFinishesStartsTheNewDisplayImmediately() async throws {
    let source = Source(input())
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.3, muted: false)
    source.volumes["w2"] = .init(wallpaperID: "w2", volume: 0.9, muted: false)
    let gateW1 = AsyncGate()
    defer { gateW1.open() }
    source.optionsReadGates["w1"] = gateW1

    let controller = makeController(source)
    controller.start()
    try await waitUntil("display 1 read is waiting") { gateW1.waitingCount == 1 }

    controller.chooseDisplay("2")
    try await waitUntil("display 2 volume arrives while display 1 is still waiting") {
      controller.volume == source.volumes["w2"]
    }
    XCTAssertEqual(source.optionsReads, ["w1", "w2"])
    gateW1.open()
    await controller.settled()
  }

  func testStoppingThePanelCancelsPendingVolumePrefetch() async throws {
    let source = Source(input())
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.3, muted: false)
    source.volumes["w2"] = .init(wallpaperID: "w2", volume: 0.8, muted: false)
    let gateW1 = AsyncGate()
    defer { gateW1.open() }
    source.optionsReadGates["w1"] = gateW1

    let controller = makeController(source)
    controller.start()
    try await waitUntil("display 1 read is waiting") { gateW1.waitingCount == 1 }

    controller.stop()
    gateW1.open()
    for _ in 0..<20 { await Task.yield() }
    XCTAssertEqual(source.optionsReads, ["w1"], "Closing the panel prevents queued prefetches from starting")
  }

  func testVolumeSaveHandsTheSliderBackAtTheReleasedValue() async throws {
    let source = Source(input())
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.8, muted: false)
    let controller = makeController(source)
    controller.start()
    await controller.settled()

    let staleRead = AsyncGate()
    defer { staleRead.open() }
    source.nextOptionsReadGate = staleRead
    source.input = input(revision: 2)
    try await waitUntil("the revision 2 volume read is waiting") { staleRead.waitingCount == 1 }
    let staleTask = try XCTUnwrap(controller.optionsReadTask)

    // The new mute flag distinguishes the post-save read from the immediate slider update.
    source.volumes["w1"]?.muted = true
    try await controller.setVolume(0.25, for: "w1")
    XCTAssertEqual(controller.volume?.volume, 0.25)
    try await waitUntil("the post-save volume read has landed") { controller.volume?.muted == true }

    staleRead.open()
    await staleTask.value
    XCTAssertEqual(controller.volume, source.volumes["w1"])
  }

  func testMuteAllIsReportedSoTheSoundCanBeLocked() async throws {
    let source = Source(input(muted: true))
    let controller = makeController(source)
    controller.start()
    XCTAssertTrue(controller.panel.wallpapersMuted)
  }

  // MARK: Scaling

  /// The same wallpaper on two displays: the panel shows and changes how it is drawn on the chosen
  /// one only, read with its sound, and shows a saved change before the next read lands.
  func testScalingFollowsTheChosenDisplayAndChangesOnlyThatDisplay() async throws {
    let source = Source(input(displays: [display("primary", shows: "w1"), display("2", shows: "w1")]))
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.5, muted: false)
    source.scaling["w1"] = ["primary": .init(mode: .fill, factor: 1), "2": .init(mode: .match, factor: 0.5)]
    let controller = makeController(source)
    controller.start()
    await controller.settled()
    XCTAssertEqual(controller.scaling, .init(mode: .fill, factor: 1))

    controller.chooseDisplay("2")
    XCTAssertEqual(controller.scaling, .init(mode: .match, factor: 0.5), "the other display's scaling, from the same read")
    XCTAssertEqual(source.optionsReads, ["w1"])

    try await controller.setScalingMode(.fillBlurred, for: "w1", on: "2")
    XCTAssertEqual(controller.scaling?.mode, .fillBlurred, "shown at once, before the next read")
    try await controller.setScalingFactor(0.8, for: "w1", on: "2")
    XCTAssertEqual(controller.scaling, .init(mode: .fillBlurred, factor: 0.8))
    XCTAssertEqual(source.performed, [
      .setScalingMode(wallpaper: "w1", display: "2", mode: .fillBlurred),
      .setScalingFactor(wallpaper: "w1", display: "2", factor: 0.8),
    ])

    await controller.settled()
    XCTAssertEqual(controller.scaling, .init(mode: .fillBlurred, factor: 0.8), "the read after the save agrees")
    controller.chooseDisplay("primary")
    XCTAssertEqual(controller.scaling, .init(mode: .fill, factor: 1), "the other display keeps its own")
  }

  func testAScaleFactorNoControlOffersIsRefusedBeforeItIsSent() async throws {
    let source = Source(input())
    let controller = makeController(source)
    controller.start()

    for factor in [0, -1, Double.nan, .infinity] {
      do {
        try await controller.setScalingFactor(factor, for: "w1", on: "primary")
        XCTFail("\(factor) is not a scale factor")
      } catch {}
    }
    XCTAssertEqual(source.performed, [])
  }

  func testARefusedScalingChangeLeavesTheSavedScalingOnShow() async throws {
    let source = Source(input())
    source.volumes["w1"] = .init(wallpaperID: "w1", volume: 0.5, muted: false)
    source.scaling["w1"] = ["primary": .init(mode: .fill, factor: 1)]
    let controller = makeController(source)
    controller.start()
    await controller.settled()

    source.failure = WallpaperActionError(message: "This display now shows another wallpaper.")
    await controller.launch(controller.key("scalingMode")) {
      try await controller.setScalingMode(.match, for: "w1", on: "primary")
    }.value
    await controller.launch(controller.key("scalingFactor")) {
      try await controller.setScalingFactor(0.5, for: "w1", on: "primary")
    }.value
    XCTAssertEqual(controller.scaling, .init(mode: .fill, factor: 1))
    XCTAssertEqual(controller.failure, "This display now shows another wallpaper.", "the refusal shows under the panel")
  }

  // MARK: The quick switcher

  func testTheBatchStaysPutWhileOpenAndAvoidsTheLastOpening() async throws {
    let source = Source(input())
    let first = makeController(source)
    first.start()
    let shown = first.stripIDs
    XCTAssertEqual(shown.first, "w1")
    XCTAssertEqual(shown.count, StatusPanelModel.stripSize)

    source.input = input(revision: 9)
    try await waitUntil("the refresh lands") { source.reads > 1 }
    XCTAssertEqual(first.stripIDs, shown, "A refresh does not move the tiles under the pointer")
    first.stop()

    let reopenedSource = Source(input())
    let reopened = makeController(reopenedSource, previousStrip: shown)
    reopened.start()
    XCTAssertEqual(reopened.stripIDs.first, "w1")
    XCTAssertTrue(Set(reopened.stripIDs.dropFirst()).isDisjoint(with: shown),
                  "The next opening shows wallpapers the last one did not")

    reopened.chooseDisplay("2")
    XCTAssertEqual(reopened.stripIDs.first, "w2", "Another display draws around its own wallpaper")
  }

  func testTheCaptionStaysWithTheBatchOnShowUntilAnotherIsDrawn() async throws {
    var favorite = input(displays: [display("primary", shows: "w1")])
    favorite.favorites = ["w5"]
    let source = Source(favorite)
    let controller = makeController(source)
    controller.start()
    XCTAssertEqual(controller.stripIDs, ["w1", "w5"])
    XCTAssertEqual(controller.panel.stripSource, .favorites)

    // A click on the one favorite: the display shows it, so a new draw would take the whole library.
    var applied = favorite
    applied.menu.displays = [display("primary", shows: "w5")]
    source.input = applied
    try await waitUntil("the panel follows the store") { controller.panel.wallpaper?.id == "w5" }
    XCTAssertEqual(controller.stripIDs, ["w1", "w5"], "The tiles under the pointer stay")
    XCTAssertEqual(controller.panel.stripSource, .favorites, "and so does what they are called")

    controller.showOtherWallpapers()
    XCTAssertEqual(controller.panel.stripSource, .all)
    XCTAssertEqual(controller.stripIDs.first, "w5")
    XCTAssertEqual(controller.stripIDs.count, StatusPanelModel.stripSize)
  }

  func testOnlyTheCoversOnShowAreStamped() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("status-panel-\(UUID().uuidString)")
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    var fixture = input(displays: [display("primary", shows: "w1", recent: ["w20", "w19"])])
    fixture.library = Self.library.map {
      .init(id: $0, title: $0, kind: .scene, previewFile: root.appendingPathComponent("\($0).jpg"), isPlayable: true)
    }
    let source = Source(fixture)
    let controller = makeController(source)
    controller.start()
    await controller.settled()

    let shown = Set(controller.panel.strip.map(\.id) + controller.panel.recent.map(\.id) + ["w1"])
    XCTAssertEqual(Set(controller.coverStamps.keys), shown, "The panel never stamps the whole library")
    XCTAssertNotNil(controller.panel.wallpaper.flatMap(controller.cover(for:)))
  }

  func testOtherDisplaysPrefetchCoverThumbnailsIntoTheImageCache() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("status-panel-covers-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }

    let png = try XCTUnwrap(Self.tinyPNGData())
    let w1Preview = root.appendingPathComponent("w1.png")
    let w2Preview = root.appendingPathComponent("w2.png")
    try png.write(to: w1Preview)
    try png.write(to: w2Preview)

    let cacheDir = root.appendingPathComponent("cache", isDirectory: true)
    let images = PanelImagePipeline(
      libraryThumbnailCache: WorkshopThumbnailCache(
        directory: cacheDir, fetcher: LibraryPreviewFetcher(),
        maxConcurrentFetches: 2, byteLimit: 4 * 1024 * 1024, keepsAnimation: false,
        sourceByteLimit: LibraryPreviewFetcher.maximumBytes),
      libraryRoot: { root })
    var fixture = input(displays: [display("primary", shows: "w1"), display("2", shows: "w2")])
    fixture.library = Self.library.map { id in
      let file: URL? = switch id {
      case "w1": w1Preview
      case "w2": w2Preview
      default: nil
      }
      return .init(id: id, title: id, kind: .scene, previewFile: file, isPlayable: true)
    }
    let source = Source(fixture)
    let controller = StatusPanelController(
      source: source, coverDisplayScale: 2, images: images,
      random: PlaylistPlannerTests.SplitMix(state: 5))
    addTeardownBlock { @MainActor in
      controller.stop()
      withExtendedLifetime(source) {}
    }

    controller.start()
    await controller.settled()

    let w2Wallpaper = try XCTUnwrap(fixture.library.first { $0.id == "w2" })
    let w2Cover = try XCTUnwrap(controller.cover(for: w2Wallpaper), "Other displays' covers are stamped")
    let pixels = Int((StatusPanelView.coverPointSize * 2).rounded(.up))
    XCTAssertNotNil(
      images.cachedImage(for: w2Cover, maxPixelSize: pixels),
      "Switching to Display 2 finds its decoded cover already in memory")
  }

  private static func tinyPNGData() -> Data? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
      data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    guard let cgImage = context.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
  }

  // MARK: Settings › General

  func testWhatAClickOpensIsSavedAndResetWithEverySetting() async throws {
    try await withRecordingPanel { panel, _ in
      let controller = panel.controller
      XCTAssertEqual(controller.statusItemClick, .panel, "A click opens the panel until the user chooses the menu")

      try await controller.setStatusItemClick(.menu)
      XCTAssertEqual(StatusItemClick.current(in: panel.defaults), .menu)
      XCTAssertEqual(controller.statusItemClick, .menu)
      XCTAssertEqual(panel.buildController().statusItemClick, .menu, "The choice survives a relaunch")

      panel.dialogs.confirmAnswer = true
      try await controller.resetAllSettings()
      XCTAssertEqual(StatusItemClick.current(in: panel.defaults), .panel)
    }
  }

  func testShowingEnergyInTheMenuBarIsOffUntilTurnedOnAndResetWithEverySetting() async throws {
    try await withRecordingPanel { panel, _ in
      let controller = panel.controller
      XCTAssertFalse(controller.isSwitchOn(.menuBarEnergy), "The icon stays alone until the user asks")

      try await controller.setSwitch(.menuBarEnergy, to: true)
      XCTAssertTrue(MenuBarEnergyPreference.isOn(in: panel.defaults))
      XCTAssertTrue(controller.isSwitchOn(.menuBarEnergy))
      XCTAssertTrue(panel.buildController().isSwitchOn(.menuBarEnergy), "The choice survives a relaunch")

      panel.dialogs.confirmAnswer = true
      try await controller.resetAllSettings()
      XCTAssertFalse(MenuBarEnergyPreference.isOn(in: panel.defaults))
    }
  }

  func testShowingTheMenuBarIconIsOnByDefaultDisablesIconControlsWhenHiddenAndResets() async throws {
    try await withRecordingPanel { panel, _ in
      let controller = panel.controller
      XCTAssertTrue(controller.isSwitchOn(.showMenuBarIcon), "Shown until turned off")
      XCTAssertTrue(controller.isSwitchEnabled(.menuBarEnergy))

      try await controller.setSwitch(.menuBarEnergy, to: true)
      try await controller.setSwitch(.showMenuBarIcon, to: false)
      XCTAssertFalse(MenuBarIconVisibility.isShown(in: panel.defaults))
      XCTAssertFalse(controller.isSwitchOn(.showMenuBarIcon))
      XCTAssertFalse(controller.isSwitchEnabled(.menuBarEnergy), "Energy use on the icon cannot change while the icon is hidden")
      XCTAssertTrue(MenuBarEnergyPreference.isOn(in: panel.defaults), "Hiding the icon keeps the saved energy choice")
      XCTAssertFalse(panel.buildController().isSwitchOn(.showMenuBarIcon), "The choice survives a relaunch")

      panel.dialogs.confirmAnswer = true
      try await controller.resetAllSettings()
      XCTAssertTrue(MenuBarIconVisibility.isShown(in: panel.defaults))
      XCTAssertTrue(controller.isSwitchOn(.showMenuBarIcon))
      XCTAssertTrue(controller.isSwitchEnabled(.menuBarEnergy))
    }
  }

  // MARK: Energy use

  /// The panel's Energy use row measures from opening to closing at the panel's pace, and a panel
  /// without a meter has no row.
  func testTheEnergyRowMeasuresOnlyWhileThePanelIsOpen() {
    let source = Source(input())
    let monitor = EnergyUsageMonitor(source: nil)
    let meter = MenuBarEnergyMeter(monitor: monitor, showsInMenuBar: false)
    source.energy = meter
    let controller = makeController(source)
    XCTAssertFalse(controller.hasEnergy)
    XCTAssertFalse(meter.isPanelOpen)

    controller.start()
    XCTAssertTrue(controller.hasEnergy)
    XCTAssertTrue(meter.isPanelOpen)
    XCTAssertEqual(controller.energy?.status, .unavailable, "Without the kernel interface the row says so")

    controller.stop()
    XCTAssertFalse(meter.isPanelOpen, "Closing the panel ends its pace")
    XCTAssertNil(controller.energy)

    let bare = makeController(Source(input()))
    bare.start()
    XCTAssertFalse(bare.hasEnergy)
    XCTAssertNil(bare.energy)
  }

  func testAFavoriteSavedFromTheMenuBarShowsInAnOpenControlPanel() async throws {
    try await withPanel { panel in
      let controller = panel.controller
      panel.store.librarySnapshot = BridgeLibrarySnapshot(
        wallpapers: [
          BridgeWallpaperEntry(
            id: "menu-bar", title: "Menu bar", kind: .video, supported: true, active: false, selected: false,
            previewPath: nil)
        ],
        scanStatus: BridgeLibraryScanStatus(scanning: false, done: 0, total: 0), sceneCount: 0,
        videoCount: 1, webpageCount: 0, unknownCount: 0)
      XCTAssertFalse(controller.favoriteIDs.contains("menu-bar"))

      try PanelPreferences.toggleFavorite("menu-bar", in: panel.defaults)
      try await waitUntil("the open panel reads the favorites again") {
        controller.favoriteIDs.contains("menu-bar")
      }

      try await controller.toggleFavorite("menu-bar")
      XCTAssertFalse(PanelPreferences.favorites(in: panel.defaults).contains("menu-bar"),
                     "The panel's own heart works on the favorites the menu bar saved, not an old copy")
    }
  }

  // MARK: The sound edits the app makes for it

  /// The menu bar panel changes the sound of the wallpaper on a display while the control panel's
  /// inspector may show another one: the inspector keeps its options and the drag on them.
  func testTheSoundOfAnotherWallpaperLeavesTheInspectorOnItsOwn() async throws {
    let bridge = SoundBridge(noPointer: .init())
    let store = BridgeStore(bridge: bridge)
    bridge.store = store
    store.librarySnapshot.wallpapers = ["open", "shown"].map {
      BridgeWallpaperEntry(
        id: $0, title: $0, kind: .video, supported: true, active: $0 == "shown", selected: $0 == "open",
        previewPath: nil)
    }
    store.appSnapshot.selectedWallpaperId = "open"
    store.wallpaperOptionsSnapshot = BridgeSnapshotFixtures.options(wallpaperId: "open", kind: .video)
    let drag = WallpaperEditorState.FieldKey(wallpaperID: "open", fieldID: "speed")
    store.editorState.setPropertyPreview(.number(value: 2), key: drag)
    let panel = try PanelFixture(store: store, bridge: bridge, displayTitles: .renderer)
    do {
      try await store.setVolumeAsync(wallpaperId: "shown", volume: 0.3, keepingOpenOptions: true)
      try await store.setMutedAsync(wallpaperId: "shown", muted: true, keepingOpenOptions: true)

      XCTAssertEqual(bridge.calls, ["volume shown 0.3", "muted shown true"])
      XCTAssertNotNil(panel.controller.inspectorOptions(for: "open"), "The inspector does not fall back to loading")
      XCTAssertEqual(store.editorState.propertyPreviews(wallpaperID: "open").map(\.propertyId), ["speed"],
                     "A drag on the inspector's wallpaper goes on")

      // An edit of the wallpaper the inspector shows still shows there.
      try await store.setVolumeAsync(wallpaperId: "open", volume: 0.6, keepingOpenOptions: true)
      XCTAssertEqual(try XCTUnwrap(panel.controller.inspectorOptions(for: "open")).volume, Double(Float(0.6)))
    } catch {
      await panel.shutdown()
      throw error
    }
    await panel.shutdown()
  }

  /// The menu bar panel's scaling path, as the app runs it for the wallpaper another display shows:
  /// the mode is saved, the factor edited and then applied, and the inspector keeps its own options
  /// and the drag on them through all three.
  func testTheScalingOfAnotherWallpaperLeavesTheInspectorOnItsOwn() async throws {
    let bridge = DisplaySettingsBridge(noPointer: .init())
    bridge.displays = [OrganizationFixtures.display("primary"), OrganizationFixtures.display("secondary")]
    bridge.monitorRows = [
      OrganizationFixtures.monitor("primary", wallpaper: "open"),
      OrganizationFixtures.monitor("secondary", wallpaper: "shown"),
    ]
    bridge.wallpapers = ["open", "shown"].map { OrganizationFixtures.wallpaper($0) }
    for id in ["open", "shown"] {
      bridge.options[id] = BridgeSnapshotFixtures.options(
        wallpaperId: id, title: id, kind: .webpage,
        displayConfigurations: ["primary", "secondary"].map {
          BridgeDisplayConfigRow(
            displayId: $0, title: $0, enabled: true, scalingMode: .fill, scalingFactor: 1, framing: .centered,
            targetFps: 30, maxFps: 60, muted: false, volume: 1, dirty: false, canRestoreDefaults: false)
        })
    }
    let store = BridgeStore(bridge: bridge)
    let panel = try PanelFixture(store: store, bridge: bridge, displayTitles: .renderer)
    do {
      for id in ["open", "shown"] { try OrganizationFixtures.installWebProject(id, in: panel.library) }
      try await store.refreshAllAsync()
      store.wallpaperOptionsSnapshot = bridge.options["open"]
      let drag = WallpaperEditorState.FieldKey(wallpaperID: "open", fieldID: "speed")
      store.editorState.setPropertyPreview(.number(value: 2), key: drag)

      try await store.setScalingModeAsync(
        wallpaperId: "shown", displayId: "secondary", mode: .fillBlurred, keepingOpenOptions: true)
      try await store.editScalingFactorAsync(
        wallpaperId: "shown", displayId: "secondary", factor: 0.8, keepingOpenOptions: true)
      try await store.applyWallpaperOptionsAsync(wallpaperId: "shown", keepingOpenOptions: true)

      XCTAssertEqual(bridge.calls, [
        "setScalingMode shown secondary fillBlurred", "editScalingFactor shown secondary 0.8",
        "applyWallpaperOptions shown false",
      ])
      XCTAssertEqual(store.wallpaperOptionsSnapshot?.wallpaperId, "open", "the inspector's options stay open")
      XCTAssertNotNil(panel.controller.inspectorOptions(for: "open"), "The inspector does not fall back to loading")
      XCTAssertEqual(store.editorState.propertyPreviews(wallpaperID: "open").map(\.propertyId), ["speed"],
                     "A drag on the inspector's wallpaper goes on")
      let saved = try XCTUnwrap(bridge.options["shown"]?.displayConfigurations.first { $0.displayId == "secondary" })
      XCTAssertEqual(saved.scalingMode, .fillBlurred)
      XCTAssertEqual(saved.scalingFactor, 0.8)
    } catch {
      await panel.shutdown()
      throw error
    }
    await panel.shutdown()
  }
}

/// Answers a sound edit as the engine does: with the options of the wallpaper it edited.
private final class SoundBridge: LayoutSnapshotBridge {
  @MainActor weak var store: BridgeStore?
  @MainActor var calls: [String] = []

  override func setVolume(wallpaperId: String, volume: Float) async throws -> BridgeWallpaperMutationBundle {
    try await edited("volume \(wallpaperId) \(volume)", wallpaperId) { $0.volume = volume }
  }

  override func setMuted(wallpaperId: String, muted: Bool) async throws -> BridgeWallpaperMutationBundle {
    try await edited("muted \(wallpaperId) \(muted)", wallpaperId) { $0.muted = muted }
  }

  @MainActor private func edited(
    _ call: String, _ id: String, _ edit: (inout BridgeWallpaperOptionsSnapshot) -> Void
  ) throws -> BridgeWallpaperMutationBundle {
    calls.append(call)
    guard let store else { throw CancellationError() }
    var options = BridgeSnapshotFixtures.options(wallpaperId: id, kind: .video)
    edit(&options)
    return BridgeWallpaperMutationBundle(
      app: store.appSnapshot, library: store.librarySnapshot, wallpaperOptions: options,
      monitorInformation: store.monitorInformationSnapshot, settings: store.settingsSnapshot)
  }
}
