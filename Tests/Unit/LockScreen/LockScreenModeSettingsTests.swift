import Foundation
import XCTest

@testable import WallpaperMachine

/// What the service keeps of each mode in the user's defaults and what it says about each mode,
/// through whole updates of the unchanged service: the keys a change of sources or of a mode's
/// switch writes, and when; what each mode's row says once an update is done; and which slots of a
/// bound Saved Playlist advance after an unlock or the end of the screen saver.
final class LockScreenModeSettingsTests: XCTestCase {
  private typealias Mode = LockScreenServiceRig.Mode

  /// The defaults keys of one mode: its switch, its sources as JSON, and the older key that keeps
  /// its all-displays wallpaper.
  private struct Keys {
    let requested: String
    let sources: String
    let wallpaperID: String
  }

  private struct SourcesRow {
    let name: String
    var lockScreen = true
    /// The mode's sources in the defaults before the change: as JSON, and under the older key.
    var json: LockScreenModeSources?
    var wallpaperID: String?
    let change: @MainActor (LockScreenWallpaperService) -> Void
    /// The same two keys after it.
    let stored: LockScreenModeSources?
    let storedWallpaperID: String?
  }

  private struct KeptRow {
    let name: String
    let modes: [Mode]
    var answering = true
    /// The screen saver shows a wallpaper of its own, which does not load, in place of the desktop's.
    var saverFails = false
    /// The screen saver is switched off while the lock screen waits for its first frame.
    var saverGoes = false
    /// Each mode's switch in the defaults once the activation is done.
    let kept: [Bool?]
  }

  /// One mode's row in the panel: whether the mode is on, its error and its status line.
  private struct ModeRow: Equatable {
    let enabled: Bool
    let error: String?
    let status: String
  }

  private struct StatusRow {
    let name: String
    /// Whether the desktop shows a wallpaper on display one.
    var desktop = true
    /// The sources of the modes switched on; nil leaves a mode off.
    var lockScreen: LockScreenSourceChoice?
    var screenSaver: LockScreenSourceChoice?
    /// What a wallpaper of a mode's own loads.
    var wallpaper = Wallpaper.failure
    /// Whether the renderer acknowledges a first frame, and the note it holds a scene with.
    var answering = true
    var held: String?
    /// Whether the lock screen is switched off again once the update is done.
    var switchedOff = false
    /// What each mode's row says once the update is done; a mode switched off says it is off.
    var lockScreenRow = ModeRow(enabled: false, error: nil, status: String(localized: "Off"))
    var screenSaverRow = ModeRow(enabled: false, error: nil, status: String(localized: "Off"))
  }

  private struct RotationRow {
    let name: String
    var lockScreen = true
    let sources: LockScreenModeSources
    /// Whether the desktop shows a wallpaper on display one, so the mode is published there.
    var published = false
    /// The displays the service can list as online, by ID.
    var online: [UInt32]?
    var away = false
    /// Whether the mode is switched off while the settle delay runs.
    var switchedOff = false
    /// What a wallpaper of the mode's own loads on display one.
    var wallpaper = Wallpaper.scene
    /// Whether the screen saver is on too, with no bound playlist, and stops just before the unlock.
    var screenSaverToo = false
    /// The wallpaper each slot of the bound playlist is at once the rotation is done, by scope.
    let slots: [String: String]
  }

  /// What a wallpaper of a mode's own loads on display one.
  private enum Wallpaper { case scene, nothing, failure }

  /// What drives a playlist rotation in a service of these tests.
  private struct Rotation {
    let resolver: LockScreenPlaylistResolver
    let center = NotificationCenter()
    let sleeper = ManualSleeper()
    let online: [UInt32]?
    let away: Away
  }

  /// Whether the displays are away, and whether the service asked.
  private final class Away {
    let away: Bool
    private(set) var asked = false

    init(_ away: Bool) {
      self.away = away
    }

    func ask() -> Bool {
      asked = true
      return away
    }
  }

  private static let lockScreen = Keys(
    requested: "WallpaperMachineAnimateLockScreen", sources: LockScreenWallpaperService.lockScreenSourcesPreference,
    wallpaperID: "WallpaperMachineLockScreenWallpaperID")
  private static let screenSaver = Keys(
    requested: "WallpaperMachineUseWallpaperAsScreenSaver",
    sources: LockScreenWallpaperService.screenSaverSourcesPreference,
    wallpaperID: "WallpaperMachineScreenSaverWallpaperID")
  private var fixture: LockScreenServiceFixture!

  override func setUpWithError() throws {
    fixture = try LockScreenServiceFixture(for: self)
  }

  override func tearDownWithError() throws {
    try fixture?.tearDown()
  }

  @MainActor
  func testAMonitorRefreshLeavesSettingsAvailableButASnapshotCannotFinishAPendingUserChange() async throws {
    let rig = LockScreenServiceRig(fixture)
    try await rig.start([.lockScreen, .screenSaver])
    let delay = ManualSleeper()
    rig.before = { step in
      if step == "scenes" { try await delay.sleep(.seconds(1)) }
    }
    let timer = try XCTUnwrap(fixture.timers.last)
    timer.fire()
    await delay.waitUntilPending()
    XCTAssertFalse(rig.service.isChangingSettings)
    timer.fire()
    XCTAssertEqual(delay.cancelledCount, 0, "A second tick must leave the background read alone")

    rig.service.retry(lockScreen: false)
    await delay.waitUntilPending()
    rig.service.refresh()
    await delay.waitUntilPending()
    XCTAssertTrue(rig.service.isChangingSettings, "The snapshot is still applying the user's retry")
    XCTAssertEqual(delay.cancelledCount, 2)
    delay.fireNext()
    await rig.settle("the retry interrupted by a snapshot")
    XCTAssertFalse(rig.service.isChangingSettings)
  }

  /// A change of a mode's sources writes them twice: as JSON, and the all-displays wallpaper under
  /// the older key, which goes when there is none; a reset removes both. A choice that changes
  /// nothing, or an invalid one, writes neither. The other mode's keys are left alone.
  @MainActor
  func testAChangeOfSourcesWritesTheJSONAndTheOlderKeyTogether() throws {
    let all = LockScreenModeSources(allDisplays: .wallpaper("w1"))
    let perDisplay = LockScreenModeSources(allDisplays: .wallpaper("w1"), usesPerDisplay: true)
    let rows = [
      SourcesRow(name: "a wallpaper for all displays", change: { $0.setSource(.wallpaper("w1"), lockScreen: true) },
        stored: all, storedWallpaperID: "w1"),
      SourcesRow(name: "a wallpaper by its ID", change: { $0.setWallpaper("w1", lockScreen: true) },
        stored: all, storedWallpaperID: "w1"),
      SourcesRow(name: "a playlist in place of a wallpaper", json: all, wallpaperID: "w1",
        change: { $0.setSource(.playlist("p1"), lockScreen: true) },
        stored: LockScreenModeSources(allDisplays: .playlist("p1")), storedWallpaperID: nil),
      SourcesRow(name: "a display's own wallpaper", json: perDisplay, wallpaperID: "w1",
        change: { $0.setSource(.wallpaper("w2"), lockScreen: true, displayUUID: "UUID-A") },
        stored: LockScreenModeSources(
          allDisplays: .wallpaper("w1"), usesPerDisplay: true, perDisplay: ["UUID-A": .wallpaper("w2")]),
        storedWallpaperID: "w1"),
      SourcesRow(name: "a display's choice, under its key in another case",
        json: LockScreenModeSources(usesPerDisplay: true, perDisplay: ["uuid-a": .sameAsDesktop]),
        change: { $0.setSource(.wallpaper("w2"), lockScreen: true, displayUUID: "UUID-A") },
        stored: LockScreenModeSources(usesPerDisplay: true, perDisplay: ["uuid-a": .wallpaper("w2")]),
        storedWallpaperID: nil),
      SourcesRow(name: "per-display sources switched on", json: all, wallpaperID: "w1",
        change: { $0.setUsesPerDisplay(true, lockScreen: true) }, stored: perDisplay, storedWallpaperID: "w1"),
      SourcesRow(name: "a reset", json: perDisplay, wallpaperID: "w1", change: { $0.resetSources(lockScreen: true) },
        stored: nil, storedWallpaperID: nil),
      SourcesRow(name: "a reset of sources only the older key holds", wallpaperID: "w1",
        change: { $0.resetSources(lockScreen: true) }, stored: nil, storedWallpaperID: nil),
      SourcesRow(name: "the same choice again", json: all, wallpaperID: "stale",
        change: { $0.setSource(.wallpaper("w1"), lockScreen: true) }, stored: all, storedWallpaperID: "stale"),
      SourcesRow(name: "per-display sources left as they were", json: all, wallpaperID: "stale",
        change: { $0.setUsesPerDisplay(false, lockScreen: true) }, stored: all, storedWallpaperID: "stale"),
      SourcesRow(name: "an invalid choice", change: { $0.setSource(.wallpaper(""), lockScreen: true) },
        stored: nil, storedWallpaperID: nil),
      SourcesRow(name: "the screen saver's wallpaper", lockScreen: false,
        change: { $0.setSource(.wallpaper("w1"), lockScreen: false) }, stored: all, storedWallpaperID: "w1"),
      SourcesRow(name: "the screen saver's reset", lockScreen: false, json: perDisplay, wallpaperID: "w1",
        change: { $0.resetSources(lockScreen: false) }, stored: nil, storedWallpaperID: nil),
    ]
    for row in rows {
      let keys = row.lockScreen ? Self.lockScreen : Self.screenSaver
      let other = row.lockScreen ? Self.screenSaver : Self.lockScreen
      clearKeys()
      fixture.defaults.set(try row.json.map { try JSONEncoder().encode($0) }, forKey: keys.sources)
      fixture.defaults.set(row.wallpaperID, forKey: keys.wallpaperID)
      let service = fixture.makeService(scenes: { [] })
      row.change(service)
      XCTAssertEqual(
        try fixture.defaults.data(forKey: keys.sources).map(LockScreenModeSources.decode), row.stored, row.name)
      XCTAssertEqual(fixture.defaults.string(forKey: keys.wallpaperID), row.storedWallpaperID, row.name)
      let sources = row.stored ?? LockScreenModeSources()
      XCTAssertEqual(row.lockScreen ? service.lockScreenSources : service.screenSaverSources, sources, row.name)
      XCTAssertEqual(
        row.lockScreen ? service.lockScreenWallpaperID : service.screenSaverWallpaperID,
        sources.allDisplays.wallpaperID, row.name)
      XCTAssertEqual(
        [other.sources, other.wallpaperID].compactMap { fixture.defaults.object(forKey: $0) }.count, 0, row.name)
    }
  }

  /// A mode's sources come from its JSON key when that decodes, else from the older key's
  /// wallpaper, shown on all displays, else there are none; reading them writes nothing back.
  @MainActor
  func testSourcesComeFromTheirJSONElseTheOlderWallpaperKey() throws {
    let stored = LockScreenModeSources(
      allDisplays: .playlist("p1"), usesPerDisplay: true, perDisplay: ["UUID-A": .wallpaper("w2")])
    let rows: [(name: String, json: Data?, wallpaperID: String?, sources: LockScreenModeSources)] = [
      ("the JSON over the older key", try JSONEncoder().encode(stored), "w1", stored),
      ("the older key", nil, "w1", LockScreenModeSources(allDisplays: .wallpaper("w1"))),
      ("an empty older key", nil, "", LockScreenModeSources()),
      ("JSON that does not decode", Data(#"{"allDisplays":{"kind":"sameAsDesktop"},"extra":true}"#.utf8), "w1",
        LockScreenModeSources(allDisplays: .wallpaper("w1"))),
      ("nothing", nil, nil, LockScreenModeSources()),
    ]
    for lockScreen in [true, false] {
      let keys = lockScreen ? Self.lockScreen : Self.screenSaver
      for row in rows {
        let name = row.name + (lockScreen ? ", lock screen" : ", screen saver")
        clearKeys()
        fixture.defaults.set(row.json, forKey: keys.sources)
        fixture.defaults.set(row.wallpaperID, forKey: keys.wallpaperID)
        let service = fixture.makeService(scenes: { [] })
        let read = [service.lockScreenSources, service.screenSaverSources]
        XCTAssertEqual(
          read, lockScreen ? [row.sources, LockScreenModeSources()] : [LockScreenModeSources(), row.sources], name)
        XCTAssertEqual(
          [service.lockScreenWallpaperID, service.screenSaverWallpaperID], read.map(\.allDisplays.wallpaperID), name)
        XCTAssertEqual(fixture.defaults.data(forKey: keys.sources), row.json, name)
        XCTAssertEqual(fixture.defaults.string(forKey: keys.wallpaperID), row.wallpaperID, name)
      }
    }
  }

  /// A start switches on each mode its switch in the defaults keeps on, and no other.
  @MainActor
  func testAStartSwitchesOnTheModesTheDefaultsKeepOn() async throws {
    for kept in [[false, false], [true, false], [false, true], [true, true]] {
      try await withFixture { fixture in
        fixture.defaults.set(kept[0], forKey: Self.lockScreen.requested)
        fixture.defaults.set(kept[1], forKey: Self.screenSaver.requested)
        let service = fixture.makeService(scenes: { [] })
        try await service.start()
        XCTAssertEqual([service.isRequested, service.screenSaverRequested], kept)
      }
    }
  }

  /// A mode's switch is kept on in the defaults only once the mode showed what it was asked for:
  /// the lock screen its first frame, the screen saver a selection with a display. Switching a mode
  /// on writes nothing, nor does announcing its configuration, and a lock screen that never showed,
  /// or still waited for its first frame when the screen saver went, is not kept on, nor is a
  /// screen saver left without a display while the lock screen shows.
  @MainActor
  func testAModeIsKeptOnOnlyOnceItShowedWhatItWasAskedFor() async throws {
    let waiting = String(localized: "Waiting for the system wallpaper renderer…")
    let rows = [
      KeptRow(name: "the lock screen with a first frame", modes: [.lockScreen], kept: [true, nil]),
      KeptRow(name: "the lock screen without one", modes: [.lockScreen], answering: false, kept: [nil, nil]),
      KeptRow(name: "the screen saver", modes: [.screenSaver], kept: [nil, true]),
      KeptRow(name: "the lock screen, beside a screen saver whose wallpaper does not load",
        modes: [.lockScreen, .screenSaver], saverFails: true, kept: [true, nil]),
      KeptRow(name: "both, the lock screen without a first frame", modes: [.lockScreen, .screenSaver],
        answering: false, kept: [nil, true]),
      KeptRow(name: "both, the screen saver switched off while the lock screen waits",
        modes: [.lockScreen, .screenSaver], answering: false, saverGoes: true, kept: [nil, false]),
    ]
    for row in rows {
      try await withRig(readinessTimeout: 2) { rig in
        let defaults = rig.fixture.defaults
        rig.answering = row.answering
        rig.answer = { [unowned rig] configuration in
          XCTAssertEqual(Self.switches(in: defaults), [nil, nil], row.name + ", when announced")
          try rig.acknowledge(configuration)
        }
        try await rig.service.start()
        if row.saverFails { rig.service.setSource(.wallpaper("w1"), lockScreen: false) }
        rig.switchOn(row.modes)
        XCTAssertEqual(Self.switches(in: defaults), [nil, nil], row.name + ", when switched on")
        if row.saverGoes {
          await rig.fixture.waitFor("the wait for a first frame") { rig.service.status == waiting }
          rig.service.setScreenSaverEnabled(false)
        }
        await rig.settle("the activation")
        XCTAssertEqual(Self.switches(in: defaults), row.kept, row.name)
      }
    }
  }

  /// Switching a mode off writes its switch off at once, before any update, and leaves the other's.
  @MainActor
  func testSwitchingAModeOffWritesItOffAtOnce() async throws {
    try await withRig(readinessTimeout: 1) { rig in
      let defaults = rig.fixture.defaults
      try await rig.start([.lockScreen, .screenSaver])
      XCTAssertEqual(Self.switches(in: defaults), [true, true])
      rig.service.setEnabled(false)
      XCTAssertEqual(Self.switches(in: defaults), [false, true])
      rig.service.setScreenSaverEnabled(false)
      XCTAssertEqual(Self.switches(in: defaults), [false, false])
      await rig.settle("the deactivation")
      XCTAssertEqual(Self.switches(in: defaults), [false, false])
    }
  }

  /// What each mode's row says once an update is done: whether the mode is on, its error and its
  /// status line, compared with the panel's words built from the keys the service uses.
  @MainActor
  func testEachModesRowSaysWhatItsUpdateFound() async throws {
    let actionRequired = String(localized: "Not enabled — action required")
    let noWallpaper = String(localized: "Waiting for an applied wallpaper on a connected display")
    let enabled = ModeRow(enabled: true, error: nil, status: String(localized: "Enabled for \(1) display(s)"))
    let selected = ModeRow(
      enabled: true, error: nil,
      status: String(localized: "Selected for \(1) display(s) — starts when macOS is idle"))
    let rows = [
      StatusRow(name: "the lock screen on a display", lockScreen: .sameAsDesktop, lockScreenRow: enabled),
      StatusRow(name: "the lock screen held with a note", lockScreen: .sameAsDesktop, held: "Paused",
        lockScreenRow: ModeRow(enabled: true, error: nil, status: enabled.status + " — Paused")),
      StatusRow(name: "the lock screen with no wallpaper on any display", desktop: false, lockScreen: .sameAsDesktop,
        lockScreenRow: ModeRow(enabled: false, error: nil, status: noWallpaper)),
      StatusRow(name: "the lock screen bound to a playlist it cannot read", lockScreen: .playlist("p1"),
        lockScreenRow: ModeRow(
          enabled: false, error: String(localized: "Saved playlist selection is unavailable."),
          status: actionRequired)),
      StatusRow(name: "both, the lock screen without a first frame", lockScreen: .sameAsDesktop,
        screenSaver: .sameAsDesktop, answering: false,
        lockScreenRow: ModeRow(
          enabled: false, error: LockScreenReadinessReader.RendererUnavailable().localizedDescription,
          status: actionRequired),
        screenSaverRow: selected),
      StatusRow(name: "the screen saver on a display", screenSaver: .sameAsDesktop, screenSaverRow: selected),
      StatusRow(name: "the screen saver following a desktop with no wallpaper", desktop: false,
        screenSaver: .sameAsDesktop, screenSaverRow: ModeRow(enabled: false, error: nil, status: noWallpaper)),
      StatusRow(name: "the screen saver's own wallpaper, with no scene for a display", screenSaver: .wallpaper("w1"),
        wallpaper: .nothing,
        screenSaverRow: ModeRow(
          enabled: false, error: nil, status: String(localized: "No compatible display available."))),
      StatusRow(name: "the screen saver's own wallpaper, which fails to load", screenSaver: .wallpaper("w1"),
        screenSaverRow: ModeRow(
          enabled: false, error: CocoaError(.fileReadNoSuchFile).localizedDescription, status: actionRequired)),
      StatusRow(name: "the lock screen switched off once it showed", lockScreen: .sameAsDesktop, switchedOff: true),
    ]
    for row in rows {
      try await withFixture(answering: row.answering, held: row.held) { fixture in
        let service = makeService(fixture, desktop: row.desktop, wallpaper: row.wallpaper)
        try await service.start()
        if let choice = row.lockScreen {
          service.setSource(choice, lockScreen: true)
          service.setEnabled(true)
        }
        if let choice = row.screenSaver {
          service.setSource(choice, lockScreen: false)
          service.setScreenSaverEnabled(true)
        }
        await fixture.waitFor("the update") { !service.isBusy }
        if row.switchedOff {
          service.setEnabled(false)
          await fixture.waitFor("the deactivation") { !service.isBusy }
        }
        XCTAssertEqual(
          ModeRow(enabled: service.isEnabled, error: service.errorMessage, status: service.status), row.lockScreenRow,
          row.name)
        XCTAssertEqual(
          ModeRow(
            enabled: service.screenSaverEnabled, error: service.screenSaverError, status: service.screenSaverStatus),
          row.screenSaverRow, row.name)
      }
    }
  }

  /// After an unlock, or the end of the screen saver, and the settle delay, a mode's bound playlist
  /// advances once in each of its slots: the all-displays slot, or each display the mode or the
  /// desktop was last published on or that is online, else each display with a source of its own,
  /// once whatever the case of its UUID. The lock screen's slots wait while the displays are away,
  /// none moves once its mode is switched off during the delay, and a mode on without a bound
  /// playlist starts no wait.
  @MainActor
  func testARotationAdvancesEachSlotOfABoundPlaylistOnce() async throws {
    let allDisplays = LockScreenModeSources(allDisplays: .playlist("P"))
    let perDisplay = LockScreenModeSources(
      usesPerDisplay: true, perDisplay: ["one": .playlist("P"), "two": .playlist("P")])
    let rows = [
      RotationRow(name: "the all-displays slot", sources: allDisplays, slots: ["all": "w1"]),
      RotationRow(name: "a display the lock screen was published on", sources: perDisplay, published: true,
        slots: ["one": "w2"]),
      RotationRow(name: "a display only the desktop was published on", sources: perDisplay, published: true,
        wallpaper: .nothing, slots: ["one": "w2"]),
      RotationRow(name: "a display only the screen saver was published on", lockScreen: false, sources: perDisplay,
        published: true, slots: ["one": "w2"]),
      RotationRow(name: "a display that is online", sources: perDisplay, online: [2], slots: ["two": "w1"]),
      RotationRow(name: "each display with a source of its own, when none is published or online", sources: perDisplay,
        online: [], slots: ["one": "w1", "two": "w1"]),
      RotationRow(name: "one display under two cases",
        sources: LockScreenModeSources(
          usesPerDisplay: true, perDisplay: ["ABC": .playlist("P"), "abc": .playlist("P")]),
        online: [], slots: ["abc": "w1"]),
      RotationRow(name: "the lock screen while the displays are away", sources: allDisplays, away: true, slots: [:]),
      RotationRow(name: "the screen saver while the displays are away", lockScreen: false, sources: allDisplays,
        away: true, slots: ["all": "w2"]),
      RotationRow(name: "the lock screen switched off during the settle delay", sources: allDisplays, switchedOff: true,
        slots: [:]),
      RotationRow(name: "the lock screen, beside a screen saver without a playlist that stopped first",
        sources: allDisplays, screenSaverToo: true, slots: ["all": "w1"]),
    ]
    for row in rows {
      try await withFixture(answering: true) { fixture in
        fixture.defaults.set(
          try JSONEncoder().encode(row.sources), forKey: (row.lockScreen ? Self.lockScreen : Self.screenSaver).sources)
        let rotation = Rotation(resolver: Self.resolver(), online: row.online, away: Away(row.away))
        let service = makeService(fixture, desktop: row.published, wallpaper: row.wallpaper, rotation: rotation)
        var updates = 0
        service.onAvailabilityChanged = { updates += 1 }
        try await service.start()
        let modes = row.screenSaverToo ? [false, row.lockScreen] : [row.lockScreen]
        modes.forEach { $0 ? service.setEnabled(true) : service.setScreenSaverEnabled(true) }
        await fixture.waitFor("the activation") { !service.isBusy }
        let before = updates
        modes.forEach { rotation.center.post(name: Self.rotationNotification(lockScreen: $0), object: nil) }
        await fixture.waitFor("the settle delay") { rotation.sleeper.pendingCount > 0 }
        if row.switchedOff { service.setEnabled(false) }
        rotation.sleeper.fireAll()
        await fixture.waitFor("the rotation") {
          row.slots.isEmpty
            ? rotation.away.asked || rotation.sleeper.cancelledCount > 0 : updates > before && !service.isBusy
        }
        XCTAssertEqual(Self.slots(of: rotation.resolver, lockScreen: row.lockScreen), row.slots, row.name)
        XCTAssertEqual(rotation.sleeper.requested.count, 1, row.name)
        await fixture.waitFor("the last update") { !service.isBusy }
      }
    }
  }

  /// Runs a row of a table on a fixture of its own, and removes that fixture before the next row
  /// starts, whether the row passes or throws: each row starts from nothing. With `answering`, a
  /// stand-in answers the extension's readiness files through the row, holding `held`, and has
  /// stopped before the fixture goes: a file it wrote during the removal would leave the fixture behind.
  @MainActor
  private func withFixture(
    answering: Bool = false, held: String? = nil, _ row: @MainActor (LockScreenServiceFixture) async throws -> Void
  ) async throws {
    let fixture = try LockScreenServiceFixture(for: self)
    let responder = answering ? fixture.readinessResponder(held: held) : nil
    var failure: (any Error)?
    do { try await row(fixture) } catch { failure = error }
    responder?.cancel()
    _ = await responder?.value
    if let failure {
      try? fixture.tearDown()
      throw failure
    }
    try fixture.tearDown()
  }

  /// Runs a row of a table on a rig over a fixture of its own (`withFixture`).
  @MainActor
  private func withRig(
    readinessTimeout: TimeInterval, _ row: @MainActor (LockScreenServiceRig) async throws -> Void
  ) async throws {
    try await withFixture { try await row(LockScreenServiceRig($0, readinessTimeout: readinessTimeout)) }
  }

  /// A service on display one, "one", of `fixture`, which also names display 2 "two". The desktop
  /// shows a wallpaper on display one when `desktop`, and a wallpaper of a mode's own loads
  /// `wallpaper`. Without a rotation no notification reaches it.
  @MainActor
  private func makeService(
    _ fixture: LockScreenServiceFixture, desktop: Bool, wallpaper: Wallpaper, rotation: Rotation? = nil
  ) -> LockScreenWallpaperService {
    let scene = Self.scene(fixture)
    return LockScreenWallpaperService(
      prepareExtension: {}, notifyConfigurationChanged: {}, scenes: { desktop ? [scene] : [] },
      wallpaperScenes: { id in
        switch wallpaper {
        case .scene: return [Self.scene(fixture, wallpaperID: id)]
        case .nothing: return []
        case .failure: throw CocoaError(.fileReadNoSuchFile)
        }
      },
      selection: LockScreenWallpaperSelection(storeURL: fixture.store, journalURL: fixture.journal, reload: {}),
      exchange: fixture.exchange, defaults: fixture.defaults, scheduleMonitor: fixture.scheduleMonitor,
      displayUUID: { [1: "one", 2: "two"][$0] }, onlineDisplayIDs: rotation?.online.map { online in { online } },
      playlistResolver: rotation?.resolver, distributedCenter: rotation?.center,
      rotationSleep: (rotation?.sleeper ?? ManualSleeper()).closure, runningExtensionBundles: { [] },
      readinessTimeout: 0.5, displaysAreAway: { rotation?.away.ask() ?? false })
  }

  private func clearKeys() {
    for keys in [Self.lockScreen, Self.screenSaver] {
      for key in [keys.requested, keys.sources, keys.wallpaperID] {
        fixture.defaults.removeObject(forKey: key)
      }
    }
  }

  /// Each mode's switch in `defaults`: on, off, or never written.
  private static func switches(in defaults: UserDefaults) -> [Bool?] {
    [lockScreen.requested, screenSaver.requested].map { defaults.object(forKey: $0) as? Bool }
  }

  private static func scene(
    _ fixture: LockScreenServiceFixture, wallpaperID: String = "2001"
  ) -> BridgeLockScreenScene {
    var scene = fixture.scene()
    scene.displayId = 1
    scene.wallpaperId = wallpaperID
    return scene
  }

  /// The notification after which a mode's bound playlist rotates: an unlock for the lock screen, the
  /// end of the screen saver for the screen saver.
  private static func rotationNotification(lockScreen: Bool) -> Notification.Name {
    lockScreen
      ? LockScreenWallpaperService.screenUnlockedNotification
      : LockScreenWallpaperService.screenSaverDidStopNotification
  }

  /// A resolver for one Saved Playlist, "P", that goes through "w1", "w2" and "w3" in order.
  @MainActor
  private static func resolver() -> LockScreenPlaylistResolver {
    var playlist = DisplayPlaylist()
    playlist.mode = .rotate
    playlist.source = .list
    playlist.order = .sequential
    playlist.wallpaperIDs = ["w1", "w2", "w3"]
    let plan = PlaylistPlan(id: "P", name: "Rotation", playlist: playlist)
    return LockScreenPlaylistResolver(
      planProvider: { $0 == plan.id ? plan : nil }, collectionProvider: { _ in [] },
      libraryProvider: { playlist.wallpaperIDs.map { LockScreenLibraryEntry(id: $0, kind: .video, supported: true) } },
      favoritesProvider: { [] }, metadataProvider: { [:] })
  }

  /// The wallpaper each slot of `resolver` that these tests use is at, by scope.
  @MainActor
  private static func slots(of resolver: LockScreenPlaylistResolver, lockScreen: Bool) -> [String: String] {
    ["all", "one", "two", "abc"].reduce(into: [:]) { slots, scope in
      slots[scope] = resolver.currentWallpaperID(lockScreen: lockScreen, scope: scope)
    }
  }
}