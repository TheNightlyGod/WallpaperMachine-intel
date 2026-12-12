import Foundation
import XCTest

@testable import WallpaperMachine

final class LockScreenWallpaperTests: XCTestCase {
  private var root: URL!
  private var store: URL { root.appendingPathComponent("Index.plist") }
  private var journal: URL { root.appendingPathComponent("journal.plist") }

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "lock-wallpaper-tests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }
  override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

  private func choice(_ name: String) -> [String: Any] {
    [
      "Content": [
        "Choices": [["Provider": name, "Configuration": Data(name.utf8), "Files": [String]()]],
        "Shuffle": "$null",
      ], "LastSet": Date(timeIntervalSince1970: 1),
    ]
  }
  private func node(_ name: String) -> [String: Any] {
    [
      "Desktop": choice(name + "-desktop"), "Idle": choice(name + "-idle"), "Type": "individual",
      "Unrelated": name,
    ]
  }
  private func fixture() -> [String: Any] {
    [
      "SystemDefault": node("system"),
      "Displays": ["one": node("display-one"), "two": node("display-two")],
      "Spaces": [
        "space-a": [
          "Default": node("default-a"),
          "Displays": ["one": node("space-one"), "two": node("space-two")],
        ]
      ],
      "Unrelated": "keep",
    ]
  }
  private func write(_ value: [String: Any]) throws {
    try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0).write(
      to: store, options: .atomic)
  }
  private func readStore() throws -> [String: Any] {
    try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: store), format: nil)
        as? [String: Any])
  }
  private func provider(_ node: [String: Any], key: String) -> String? {
    let content = (node[key] as? [String: Any])?["Content"] as? [String: Any]
    return (content?["Choices"] as? [[String: Any]])?.first?["Provider"] as? String
  }

  @MainActor
  private func assertDiskRecovery(restores original: [String: Any]) async throws {
    let copy = root.appendingPathComponent("recovery-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
    let copiedStore = copy.appendingPathComponent("Index.plist")
    let copiedJournal = copy.appendingPathComponent("journal.plist")
    try FileManager.default.copyItem(at: store, to: copiedStore)
    try FileManager.default.copyItem(at: journal, to: copiedJournal)
    let recovered = LockScreenWallpaperSelection(
      storeURL: copiedStore, journalURL: copiedJournal, reload: {})
    try await recovered.recover()
    let restored = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: copiedStore), format: nil)
        as? [String: Any])
    XCTAssertEqual(restored as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copiedJournal.path))
  }

  @MainActor
  func testRestorationKeepsJournalUntilAsyncConfirmationAndSurvivesCancellation() async throws {
    let original = fixture()
    try write(original)
    let sleeper = ManualSleeper()
    var waitForConfirmation = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        if waitForConfirmation { try await sleeper.sleep(.seconds(1)) }
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    let pendingJournal = try Data(contentsOf: journal)
    waitForConfirmation = true
    let restoring = Task {
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    }
    await sleeper.waitUntilPending()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertEqual(try Data(contentsOf: journal), pendingJournal)
    restoring.cancel()
    await XCTAssertThrowsErrorAsync(try await restoring.value) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(try Data(contentsOf: journal), pendingJournal)
    waitForConfirmation = false
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// A reload can fail, or a newer update can cancel it, after the store write has already handed
  /// a display's fields back. Asking for that display again takes them again: the system's choices
  /// there are not a change made outside the app, and the journal covers them throughout.
  @MainActor
  func testFieldsHandedBackBeforeAFailedReloadAreTakenAgain() async throws {
    for cancelled in [true, false] {
      for globalIdle in [false, true] {
        var original = fixture()
        if globalIdle {
          original["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": choice("default")]
        }
        try write(original)
        let sleeper = ManualSleeper()
        var failReload = false
        let selection = LockScreenWallpaperSelection(
          storeURL: store, journalURL: journal,
          reload: {
            guard failReload else { return }
            if cancelled { try await sleeper.sleep(.seconds(1)) }
            throw CocoaError(.executableRuntimeMismatch)
          })
        try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
        let taken = try Data(contentsOf: journal)
        failReload = true
        let handingBack = Task {
          try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
        }
        if cancelled {
          await sleeper.waitUntilPending()
          handingBack.cancel()
        }
        await XCTAssertThrowsErrorAsync(try await handingBack.value) {
          XCTAssertEqual($0 is CancellationError, cancelled)
        }
        XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
        XCTAssertEqual(try Data(contentsOf: journal), taken)
        try await assertDiskRecovery(restores: original)
        failReload = false
        await XCTAssertNoThrowAsync(
          try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]),
          "cancelled: \(cancelled), global idle: \(globalIdle)")
        let display = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
        XCTAssertEqual(provider(display, key: "Desktop"), LockScreenConfiguration.extensionIdentifier)
        XCTAssertEqual(provider(display, key: "Idle"), LockScreenConfiguration.extensionIdentifier)
        try await assertDiskRecovery(restores: original)
        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
        XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
      }
    }
  }

  /// The journal keeps fields a failed reload left handed back only until a later reload confirms
  /// the store: that update archives them and prunes the journal to the fields still taken.
  @MainActor
  func testConfirmedReloadPrunesFieldsAFailedReloadLeftHandedBack() async throws {
    let original = fixture()
    try write(original)
    var failReload = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: { if failReload { throw CocoaError(.executableRuntimeMismatch) } })
    try await selection.synchronize(desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"])
    let union = try Data(contentsOf: journal)
    failReload = true
    await XCTAssertThrowsErrorAsync(
      try await selection.synchronize(desktopDisplays: ["two"], screenSaverDisplays: ["two"]))
    XCTAssertEqual(try Data(contentsOf: journal), union)
    failReload = false
    try await selection.synchronize(desktopDisplays: ["two"], screenSaverDisplays: ["two"], revision: "two")
    let journaled = try XCTUnwrap(PropertyListSerialization.propertyList(
      from: Data(contentsOf: journal), format: nil) as? [[String: Any]])
    XCTAssertFalse(journaled.contains { ($0["path"] as? [String])?.last == "one" })
    let archive = journal.deletingLastPathComponent().appendingPathComponent("restored-" + journal.lastPathComponent)
    let saved = try XCTUnwrap(PropertyListSerialization.propertyList(
      from: Data(contentsOf: archive), format: nil) as? [[String: Any]])
    let display = try XCTUnwrap(saved.first { $0["path"] as? [String] == ["Displays", "one"] })
    XCTAssertEqual(Set(try XCTUnwrap(display["fields"] as? [String])), ["Desktop", "Idle"])
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// WallpaperAgent can write its old selection back before it reloads. The fields a failed reload
  /// left handed back are then ours again, and the journal still restores them.
  @MainActor
  func testSelectionWrittenBackBeforeTheReloadIsStillRestored() async throws {
    for takeAgain in [false, true] {
      let original = fixture()
      try write(original)
      var failReload = false
      let selection = LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal,
        reload: { if failReload { throw CocoaError(.executableRuntimeMismatch) } })
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
      let stale = try Data(contentsOf: store)
      failReload = true
      await XCTAssertThrowsErrorAsync(
        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: []))
      try stale.write(to: store, options: .atomic)
      try await assertDiskRecovery(restores: original)
      failReload = false
      if takeAgain {
        try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
        XCTAssertEqual(try Data(contentsOf: store), stale)
        try await assertDiskRecovery(restores: original)
      }
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
      XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }
  }

  /// A choice made in System Settings while a hand-back's reload was failing is what the union
  /// journals when the fields are taken again, so recovery and the next hand-back restore it.
  @MainActor
  func testChoiceMadeBeforeHandedBackFieldsAreTakenAgainIsTheOneRestored() async throws {
    let original = fixture()
    try write(original)
    var failReload = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: { if failReload { throw CocoaError(.executableRuntimeMismatch) } })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    failReload = true
    await XCTAssertThrowsErrorAsync(
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: []))
    var changed = try readStore()
    var displays = try XCTUnwrap(changed["Displays"] as? [String: [String: Any]])
    displays["one"]?["Desktop"] = choice("latest-desktop")
    changed["Displays"] = displays
    try write(changed)
    await XCTAssertThrowsErrorAsync(
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    ) { XCTAssertTrue($0 is CocoaError) }
    try await assertDiskRecovery(restores: changed)
    failReload = false
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, changed as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// The poster ledger keeps a poster the journal still names (it was on the desktop when the
  /// lock screen took that selection over), so the journal says which picture files it writes back.
  @MainActor
  func testTheJournalNamesThePictureFilesItWritesBack() async throws {
    let poster = root.appendingPathComponent("DesktopPosters/poster-1.jpg")
    let configuration = try PropertyListSerialization.data(
      fromPropertyList: ["type": "imageFile", "url": ["relative": poster.absoluteString]], format: .binary, options: 0)
    var display = node("display-one")
    display["Desktop"] = [
      "Content": ["Choices": [["Provider": "com.apple.wallpaper.choice.image", "Configuration": configuration,
                               "Files": [String]()]], "Shuffle": "$null"],
      "LastSet": Date(timeIntervalSince1970: 1),
    ]
    var original = fixture()
    original["Displays"] = ["one": display, "two": node("display-two")]
    try write(original)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {})
    var references = LockScreenWallpaperSelection.PictureReferences(journal: journal)

    XCTAssertTrue(try references.read().isEmpty)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [])
    XCTAssertEqual(try references.read(), [poster.standardizedFileURL])

    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    XCTAssertEqual(try references.read(), [poster.standardizedFileURL], "archive replay can still restore this poster")

    original["Displays"] = ["one": node("new-choice"), "two": node("display-two")]
    try write(original)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [])
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertTrue(try references.read().isEmpty, "a newer archived baseline releases the old poster")

    // A journal that is there but cannot be read is not an empty one.
    try Data("not a journal".utf8).write(to: journal)
    XCTAssertThrowsError(try references.read())
  }

  @MainActor
  func testReplacingAJournalWithTheSameSizeAndModificationDateRefreshesItsPictures() throws {
    func journalData(_ picture: URL) throws -> Data {
      let configuration = try PropertyListSerialization.data(
        fromPropertyList: ["url": ["relative": picture.absoluteString]], format: .binary, options: 0)
      let node = try PropertyListSerialization.data(fromPropertyList: [
        "Desktop": ["Content": ["Choices": [["Provider": "com.apple.wallpaper.choice.image", "Configuration": configuration]]]]
      ], format: .binary, options: 0)
      let entry: [String: Any] = ["path": ["Displays", "one"], "created": false, "original": node]
      return try PropertyListSerialization.data(fromPropertyList: [entry], format: .binary, options: 0)
    }
    let first = root.appendingPathComponent("a.jpg"), second = root.appendingPathComponent("b.jpg")
    let a = try journalData(first), b = try journalData(second)
    XCTAssertEqual(a.count, b.count)
    var references = LockScreenWallpaperSelection.PictureReferences(journal: journal)
    let attributes: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 10)]
    try a.write(to: journal, options: .atomic)
    try FileManager.default.setAttributes(attributes, ofItemAtPath: journal.path)
    XCTAssertEqual(try references.read(), [first.standardizedFileURL])
    try b.write(to: journal, options: .atomic)
    try FileManager.default.setAttributes(attributes, ofItemAtPath: journal.path)
    XCTAssertEqual(try references.read(), [second.standardizedFileURL])
  }

  @MainActor
  func testPartialRestoreKeepsBothOriginalsUntilAsyncConfirmation() async throws {
    let original = fixture()
    try write(original)
    let sleeper = ManualSleeper()
    var waitForConfirmation = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        if waitForConfirmation { try await sleeper.sleep(.seconds(1)) }
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    let bothOriginals = try Data(contentsOf: journal)
    waitForConfirmation = true
    let restoring = Task {
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
    }
    await sleeper.waitUntilPending()
    XCTAssertEqual(try Data(contentsOf: journal), bothOriginals)
    try await assertDiskRecovery(restores: original)
    sleeper.fireNext()
    try await restoring.value
    XCTAssertNotEqual(try Data(contentsOf: journal), bothOriginals)
    waitForConfirmation = false
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testSharedCoordinatorKeepsPosterWriterBehindConfirmedNativeRestoration() async throws {
    let original = fixture()
    try write(original)
    let sleeper = ManualSleeper()
    var clock: TimeInterval = 1_000
    var process = SystemWallpaperStore.AgentIdentity(
      pid: 10, userID: 501, realUserID: 501, executable: SystemWallpaperStore.agentExecutable,
      startSeconds: 900, startMicroseconds: 0)
    var waitForConfirmation = false
    let coordinator = SystemWallpaperStore(
      storeURL: store, agents: { [process] }, signal: { _ in },
      isRunning: { $0 == process }, now: { clock },
      wait: { interval in
        if waitForConfirmation { try await sleeper.sleep(.seconds(1)) }
        clock += interval
        process.pid += 1
        process.startSeconds = UInt64(clock)
        process.startMicroseconds = UInt64((clock - floor(clock)) * 1_000_000)
      }, userID: 501)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { try await coordinator.reload() },
      coordinator: coordinator)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    waitForConfirmation = true
    let restoring = Task {
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    }
    await sleeper.waitUntilPending()
    var writerEntered = false
    let poster = Task {
      try await coordinator.transaction {
        writerEntered = true
        XCTAssertFalse(FileManager.default.fileExists(atPath: self.journal.path))
        XCTAssertEqual(try self.readStore() as NSDictionary, original as NSDictionary)
      }
    }
    for _ in 0..<10 { await Task.yield() }
    XCTAssertFalse(writerEntered)
    XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    sleeper.fireNext()
    try await restoring.value
    try await poster.value
    XCTAssertTrue(writerEntered)
  }

  @MainActor
  func testNativeSelectionTargetsOnlyOwnedDisplaysAndRestoresIndependentOriginals() async throws {
    let original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    let selected = try readStore()
    let displays = try XCTUnwrap(selected["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(
      provider(try XCTUnwrap(displays["one"]), key: "Desktop"),
      LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(
      provider(try XCTUnwrap(displays["one"]), key: "Idle"),
      LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(
      displays["two"] as NSDictionary?,
      (original["Displays"] as? [String: Any])?["two"] as? NSDictionary)
    XCTAssertEqual(
      selected["AllSpacesAndDisplays"] as? NSDictionary,
      original["AllSpacesAndDisplays"] as? NSDictionary)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testWallpaperRevisionInvalidatesEverySpaceAndKeepsRestorationOriginals() async throws {
    var original = fixture()
    var spaces = try XCTUnwrap(original["Spaces"] as? [String: Any])
    spaces["space-b"] = ["Default": node("default-b"), "Displays": ["one": node("other-space")]]
    original["Spaces"] = spaces
    try write(original)
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "wallpaper-a")
    let first = try readStore()
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "wallpaper-b")
    let second = try readStore()
    func configurations(_ root: [String: Any]) throws -> [Data] {
      let displays = try XCTUnwrap(root["Displays"] as? [String: [String: Any]])
      let spaces = try XCTUnwrap(root["Spaces"] as? [String: [String: Any]])
      var nodes = [try XCTUnwrap(displays["one"])]
      for key in spaces.keys.sorted() {
        let perDisplay = try XCTUnwrap(spaces[key]?["Displays"] as? [String: [String: Any]])
        nodes.append(try XCTUnwrap(perDisplay["one"]))
      }
      return try nodes.flatMap { node in
        try ["Desktop", "Idle"].map { key in
          let value = try XCTUnwrap(node[key] as? [String: Any])
          let content = try XCTUnwrap(value["Content"] as? [String: Any])
          let choices = try XCTUnwrap(content["Choices"] as? [[String: Any]])
          return try XCTUnwrap(choices.first?["Configuration"] as? Data)
        }
      }
    }
    let before = try configurations(first)
    let after = try configurations(second)
    for (old, new) in zip(before, after) { XCTAssertNotEqual(old, new) }
    XCTAssertEqual(reloads, 2)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "wallpaper-b")
    XCTAssertEqual(reloads, 2, "Unchanged publication must not reload WallpaperAgent")
    XCTAssertEqual(try readStore() as NSDictionary, second as NSDictionary)
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testRapidRevisionsConfirmWhenWallpaperAgentUpdatesLastUseOnEachReload() async throws {
    let original = fixture()
    try write(original)
    var clock: TimeInterval = 1_000
    var process = SystemWallpaperStore.AgentIdentity(
      pid: 10, userID: 501, realUserID: 501, executable: SystemWallpaperStore.agentExecutable,
      startSeconds: 900, startMicroseconds: 0)
    let coordinator = SystemWallpaperStore(
      storeURL: store, agents: { [process] }, signal: { _ in },
      isRunning: { $0 == process }, now: { clock },
      wait: { interval in
        clock += interval
        process.pid += 1
        process.startSeconds = UInt64(clock)
        process.startMicroseconds = UInt64((clock - floor(clock)) * 1_000_000)
        // Simulate WallpaperAgent advancing LastUse on the active display as soon as it starts.
        var current = try self.readStore()
        if var displays = current["Displays"] as? [String: Any],
          var display = displays["one"] as? [String: Any]
        {
          for field in ["Desktop", "Idle"] {
            if var choice = display[field] as? [String: Any] {
              choice["LastUse"] = Date(timeIntervalSince1970: clock + 0.25)
              display[field] = choice
            }
          }
          displays["one"] = display
          current["Displays"] = displays
          try self.write(current)
        }
      }, userID: 501)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { try await coordinator.reload() },
      coordinator: coordinator)
    for index in 1...6 {
      try await selection.synchronize(
        desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "wallpaper-\(index)")
    }
    let final = try readStore()
    let display = try XCTUnwrap((final["Displays"] as? [String: Any])?["one"] as? [String: Any])
    let content = try XCTUnwrap((display["Desktop"] as? [String: Any])?["Content"] as? [String: Any])
    let choices = try XCTUnwrap(content["Choices"] as? [[String: Any]])
    XCTAssertEqual(choices.first?["Configuration"] as? Data, Data("current:wallpaper-6".utf8))
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    var restored = try readStore()
    if var displays = restored["Displays"] as? [String: Any],
      var restoredDisplay = displays["one"] as? [String: Any]
    {
      for field in ["Desktop", "Idle"] {
        if var choice = restoredDisplay[field] as? [String: Any] {
          XCTAssertNotNil(choice.removeValue(forKey: "LastUse"))
          restoredDisplay[field] = choice
        }
      }
      displays["one"] = restoredDisplay
      restored["Displays"] = displays
    }
    XCTAssertEqual(restored as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testLargeStoreRevisionsAndRecoveryPreserveEverySpaceAndUnownedChoice() async throws {
    var original = fixture()
    let spaceIDs = [""] + (0..<256).map { "space-\($0)" }
    original["Spaces"] = Dictionary(uniqueKeysWithValues: spaceIDs.enumerated().map { index, id in
      var displays: [String: Any] = ["two": node("unowned-\(index)")]
      if index.isMultiple(of: 2) { displays["one"] = node("owned-\(index)") }
      return (id, ["Default": node("default-\(index)"), "Displays": displays, "Unrelated": id] as [String: Any])
    })
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"], revision: "first")
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "second")
    let journalBeforeSwitch = try Data(contentsOf: journal)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "third")
    XCTAssertEqual(try Data(contentsOf: journal), journalBeforeSwitch)
    let selected = try readStore()
    let spaces = try XCTUnwrap(selected["Spaces"] as? [String: [String: Any]])
    let originalSpaces = try XCTUnwrap(original["Spaces"] as? [String: [String: Any]])
    XCTAssertEqual(Set(spaces.keys), Set(spaceIDs))
    for id in spaceIDs {
      let space = try XCTUnwrap(spaces[id])
      let displays = try XCTUnwrap(space["Displays"] as? [String: [String: Any]])
      let owned = try XCTUnwrap(displays["one"])
      for field in ["Desktop", "Idle"] {
        XCTAssertEqual(provider(owned, key: field), LockScreenConfiguration.extensionIdentifier)
        let choice = try XCTUnwrap(owned[field] as? [String: Any])
        let content = try XCTUnwrap(choice["Content"] as? [String: Any])
        let choices = try XCTUnwrap(content["Choices"] as? [[String: Any]])
        XCTAssertEqual(choices.first?["Configuration"] as? Data, Data("current:third".utf8))
      }
      let originalDisplays = try XCTUnwrap(originalSpaces[id]?["Displays"] as? [String: [String: Any]])
      XCTAssertEqual(displays["two"] as NSDictionary?, originalDisplays["two"] as NSDictionary?)
      XCTAssertEqual(space["Default"] as? NSDictionary, originalSpaces[id]?["Default"] as? NSDictionary)
      XCTAssertEqual(space["Unrelated"] as? String, id)
    }
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"], revision: "third")
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testLargeStoreCoordinatorConfirmsRevisionsAndReplaysStaleSpacesWithoutLosingOriginals() async throws {
    var original = fixture()
    let spaceIDs = [""] + (0..<1753).map { "space-\($0)" }
    original["Spaces"] = Dictionary(uniqueKeysWithValues: spaceIDs.map { id in
      (id, ["Default": node("default-\(id)"),
        "Displays": ["one": node("owned-\(id)"), "two": node("unowned-\(id)")]])
    })
    try write(original)
    var generation: UInt64 = 1
    var stale: [String: Any]?
    let coordinator = SystemWallpaperStore(
      storeURL: store,
      agents: {
        [SystemWallpaperStore.AgentIdentity(
          pid: Int32(generation), userID: 501, realUserID: 501,
          executable: SystemWallpaperStore.agentExecutable,
          startSeconds: generation, startMicroseconds: 0)]
      },
      signal: { _ in
        if let replay = stale {
          try self.write(replay)
          stale = nil
        }
        generation += 1
      },
      isRunning: { $0.pid == Int32(generation) }, now: { 0 }, wait: { _ in }, userID: 501)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: { try await coordinator.reload() }, coordinator: coordinator)
    try await selection.synchronize(
      desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "first")
    let journalBeforeSwitch = try Data(contentsOf: journal)
    stale = try readStore()
    stale?["Unrelated"] = "external metadata"
    try await selection.synchronize(
      desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "second")
    XCTAssertNil(stale)
    XCTAssertEqual(generation, 4)
    XCTAssertEqual(try Data(contentsOf: journal), journalBeforeSwitch)
    let selected = try readStore()
    let spaces = try XCTUnwrap(selected["Spaces"] as? [String: [String: Any]])
    let originalSpaces = try XCTUnwrap(original["Spaces"] as? [String: [String: Any]])
    XCTAssertEqual(Set(spaces.keys), Set(spaceIDs))
    for id in spaceIDs {
      let space = try XCTUnwrap(spaces[id])
      let displays = try XCTUnwrap(space["Displays"] as? [String: [String: Any]])
      let owned = try XCTUnwrap(displays["one"])
      for field in ["Desktop", "Idle"] {
        XCTAssertEqual(provider(owned, key: field), LockScreenConfiguration.extensionIdentifier)
        let content = (owned[field] as? [String: Any])?["Content"] as? [String: Any]
        let choices = content?["Choices"] as? [[String: Any]]
        XCTAssertEqual(choices?.first?["Configuration"] as? Data, Data("current:second".utf8))
      }
      let priorDisplays = try XCTUnwrap(originalSpaces[id]?["Displays"] as? [String: [String: Any]])
      XCTAssertEqual(displays["two"] as NSDictionary?, priorDisplays["two"] as NSDictionary?)
      XCTAssertEqual(space["Default"] as? NSDictionary, originalSpaces[id]?["Default"] as? NSDictionary)
    }
    original["Unrelated"] = "external metadata"
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testExternalDesktopEditSurvivesWhileOwnedIdleSelectionRestores() async throws {
    try write(fixture())
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var external = try readStore()
    var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
    displays["one"]?["Desktop"] = choice("user-selected")
    displays["one"]?["Unrelated"] = "new-user-value"
    external["Displays"] = displays
    try write(external)
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    let restored = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(provider(restored, key: "Desktop"), "user-selected")
    XCTAssertEqual(provider(restored, key: "Idle"), "display-one-idle")
    XCTAssertEqual(restored["Unrelated"] as? String, "new-user-value")
  }

  @MainActor
  func testReloadFailureLeavesRecoverableJournalInsteadOfLosingOriginals() async throws {
    let original = fixture()
    try write(original)
    let failing = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { throw CocoaError(.executableRuntimeMismatch) }
    )
    await XCTAssertThrowsErrorAsync(try await failing.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
    XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testNewSpaceInheritedSelectionIsRemovedRatherThanInventingAnOriginal() async throws {
    var original = fixture()
    original["Spaces"] = ["space-a": ["Default": node("default-a"), "Displays": [String: Any]()]]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }
  @MainActor
  func testInheritedDisplayChoicesRemainCompleteWithEitherModeEnabled() async throws {
    for linked in [false, true] {
      for missingDisplay in [false, true] {
        for saver in [false, true] {
          let baseline = linked ? linkedDefault() : node("inherited")
          let original: [String: Any] = [
            "SystemDefault": baseline,
            "Displays": missingDisplay ? [:] : ["one": baseline],
            "Spaces": ["space-a": ["Default": baseline, "Displays": [String: Any]()]],
          ]
          try write(original)
          let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
          func assertComplete(desktop: Bool, idle: Bool) throws {
            let selected = try readStore()
            let space = try XCTUnwrap((selected["Spaces"] as? [String: [String: Any]])?["space-a"])
            for container in [selected, space] {
              let display = try XCTUnwrap((container["Displays"] as? [String: [String: Any]])?["one"])
              XCTAssertEqual(display["Type"] as? String, "individual")
              for (key, enabled) in [("Desktop", desktop), ("Idle", idle)] {
                // WallpaperAgent rejects the entire Index when either required
                // field is absent, even for an inactive Space.
                XCTAssertNotNil(display[key] as? [String: Any])
                XCTAssertEqual(provider(display, key: key), enabled
                  ? LockScreenConfiguration.extensionIdentifier
                  : linked ? "default" : "inherited-" + key.lowercased())
              }
            }
          }
          try await selection.synchronize(
            desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : [])
          try assertComplete(desktop: !saver, idle: saver)
          try await assertDiskRecovery(restores: original)
          try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
          try assertComplete(desktop: true, idle: true)
          try await selection.synchronize(
            desktopDisplays: saver ? ["one"] : [], screenSaverDisplays: saver ? [] : ["one"])
          try assertComplete(desktop: saver, idle: !saver)
          try await assertDiskRecovery(restores: original)
          try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
          XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
        }
      }
    }
  }

  @MainActor
  func testExternalChoiceOnSynthesizedSpaceSurvivesRecovery() async throws {
    for saver in [false, true] {
      var original = fixture()
      original["Spaces"] = ["space-a": ["Default": node("default-a"), "Displays": [String: Any]()]]
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(
        desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : [])
      var external = try readStore()
      var spaces = try XCTUnwrap(external["Spaces"] as? [String: [String: Any]])
      var displays = try XCTUnwrap(spaces["space-a"]?["Displays"] as? [String: [String: Any]])
      let untouched = saver ? "Desktop" : "Idle"
      displays["one"]?[untouched] = choice("user-choice")
      spaces["space-a"]?["Displays"] = displays
      external["Spaces"] = spaces
      try write(external)
      let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await recovered.recover()
      let space = try XCTUnwrap((try readStore()["Spaces"] as? [String: [String: Any]])?["space-a"])
      let restored = try XCTUnwrap((space["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(restored, key: untouched), "user-choice")
      XCTAssertEqual(provider(restored, key: saver ? "Idle" : "Desktop"),
        saver ? "display-one-idle" : "display-one-desktop")
    }
  }

  @MainActor
  func testInheritedChoicesStayRecoverableIfReloadFails() async throws {
    for saver in [false, true] {
      var original = fixture()
      original["Spaces"] = ["space-a": ["Default": node("default-a"), "Displays": [String: Any]()]]
      try write(original)
      let selection = LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: { throw CocoaError(.executableRuntimeMismatch) })
      await XCTAssertThrowsErrorAsync(try await selection.synchronize(
        desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : []))
      try await assertDiskRecovery(restores: original)
    }
  }

  @MainActor
  func testSystemCopiedFallbackIsRestoredWithoutOverwritingOtherAppGlobalChoice() async throws {
    let original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var systemChanged = try readStore()
    let owned = try XCTUnwrap((systemChanged["Displays"] as? [String: [String: Any]])?["one"])
    var copied = try XCTUnwrap(systemChanged["SystemDefault"] as? [String: Any])
    copied["Desktop"] = owned["Desktop"]
    copied["Idle"] = owned["Idle"]
    systemChanged["SystemDefault"] = copied
    systemChanged["AllSpacesAndDisplays"] = ["Linked": choice("another-app"), "Type": "linked"]
    try write(systemChanged)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    let restored = try readStore()
    XCTAssertEqual(
      restored["SystemDefault"] as? NSDictionary, original["SystemDefault"] as? NSDictionary)
    XCTAssertEqual(
      restored["AllSpacesAndDisplays"] as? NSDictionary,
      systemChanged["AllSpacesAndDisplays"] as? NSDictionary)
  }

  @MainActor
  func testConflictingGlobalLinkedWallpaperIsRejectedWithoutChangingStore() throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = ["Linked": choice("another-app"), "Type": "linked"]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    XCTAssertThrowsError(try selection.checkCompatibility())
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  private func linkedDefault() -> [String: Any] {
    ["Type": "linked", "Linked": choice("default"), "Unrelated": "keep"]
  }

  @MainActor
  func testDefaultLinkedWallpaperSupportsIndependentModesAndExactRecovery() async throws {
    for populated in [false, true] {
      for firstSaver in [false, true] {
        for remainingSaver in [false, true] {
          let linked = linkedDefault()
          let original: [String: Any] = [
            "AllSpacesAndDisplays": linked, "SystemDefault": linked,
            "Displays": populated ? ["one": linked, "two": linked] : [:],
            "Spaces": populated ? ["space-a": ["Default": linked, "Displays": ["one": linked]]] : [:],
          ]
          try write(original)
          var reloads = 0
          let selection = LockScreenWallpaperSelection(
            storeURL: store, journalURL: journal, reload: { reloads += 1 })
          try selection.checkCompatibility()
          try await selection.synchronize(
            desktopDisplays: firstSaver ? [] : ["one"], screenSaverDisplays: firstSaver ? ["one"] : [])
          var selected = try readStore()
          var display = try XCTUnwrap((selected["Displays"] as? [String: [String: Any]])?["one"])
          XCTAssertEqual(provider(display, key: firstSaver ? "Idle" : "Desktop"),
            LockScreenConfiguration.extensionIdentifier)
          XCTAssertEqual(provider(display, key: firstSaver ? "Desktop" : "Idle"), "default")
          let global = try XCTUnwrap(selected["AllSpacesAndDisplays"] as? [String: Any])
          XCTAssertEqual(global["Type"] as? String, firstSaver ? "desktop" : "idle")
          XCTAssertNil(global[firstSaver ? "Idle" : "Desktop"])
          XCTAssertEqual(provider(global, key: firstSaver ? "Desktop" : "Idle"), "default")
          try await assertDiskRecovery(restores: original)
          try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
          XCTAssertNil(try readStore()["AllSpacesAndDisplays"])
          try await assertDiskRecovery(restores: original)
          try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
          XCTAssertEqual(reloads, 2, "An unchanged selection must not reload the system service")
          try await selection.synchronize(
            desktopDisplays: remainingSaver ? [] : ["one"],
            screenSaverDisplays: remainingSaver ? ["one"] : [])
          selected = try readStore()
          display = try XCTUnwrap((selected["Displays"] as? [String: [String: Any]])?["one"])
          XCTAssertEqual(provider(display, key: remainingSaver ? "Idle" : "Desktop"),
            LockScreenConfiguration.extensionIdentifier)
          XCTAssertEqual(provider(display, key: remainingSaver ? "Desktop" : "Idle"), "default")
          try await assertDiskRecovery(restores: original)
          try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
          XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
        }
      }
    }
  }

  @MainActor
  func testLinkedDefaultPreservesExternalChangesToUnownedChoices() async throws {
    for saver in [false, true] {
      for enableBoth in [false, true] {
        let linked = linkedDefault()
        let original: [String: Any] = [
          "AllSpacesAndDisplays": linked, "SystemDefault": linked,
          "Displays": ["one": linked], "Spaces": [String: Any](),
        ]
        try write(original)
        let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
        try await selection.synchronize(
          desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : [])
        let untouched = saver ? "Desktop" : "Idle"
        var external = try readStore()
        var global = try XCTUnwrap(external["AllSpacesAndDisplays"] as? [String: Any])
        global[untouched] = choice("user-global")
        global["Unrelated"] = "new-global-metadata"
        external["AllSpacesAndDisplays"] = global
        var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
        displays["one"]?[untouched] = choice("user-display")
        displays["one"]?["Unrelated"] = "new-display-metadata"
        external["Displays"] = displays
        try write(external)
        if enableBoth {
          try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
        }
        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
        let restored = try readStore()
        let restoredGlobal = try XCTUnwrap(restored["AllSpacesAndDisplays"] as? [String: Any])
        let restoredDisplay = try XCTUnwrap((restored["Displays"] as? [String: [String: Any]])?["one"])
        XCTAssertEqual(provider(restoredGlobal, key: untouched), "user-global")
        XCTAssertEqual(provider(restoredDisplay, key: untouched), "user-display")
        XCTAssertEqual(provider(restoredGlobal, key: saver ? "Idle" : "Desktop"), "default")
        XCTAssertEqual(provider(restoredDisplay, key: saver ? "Idle" : "Desktop"), "default")
        XCTAssertEqual(restoredGlobal["Unrelated"] as? String, "new-global-metadata")
        XCTAssertEqual(restoredDisplay["Unrelated"] as? String, "new-display-metadata")
      }
    }
  }

  @MainActor
  func testExternalGlobalLinkedChoiceSurvivesDisablingBothModes() async throws {
    for name in ["default", "another-app"] {
      let linked = linkedDefault()
      try write([
        "AllSpacesAndDisplays": linked, "SystemDefault": linked,
        "Displays": ["one": linked], "Spaces": [String: Any](),
      ])
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
      var external = try readStore()
      let replacement: [String: Any] = [
        "Type": "linked", "Linked": choice(name), "Unrelated": "user-change",
      ]
      external["AllSpacesAndDisplays"] = replacement
      try write(external)
      await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore()["AllSpacesAndDisplays"] as? NSDictionary, replacement as NSDictionary)
    }
  }

  @MainActor
  func testNewGlobalDesktopIsSavedWhenLockScreenJoinsAnActiveSaver() async throws {
    try write(fixture())
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
    var external = try readStore()
    let desktop: [String: Any] = ["Type": "desktop", "Desktop": choice("user-desktop")]
    external["AllSpacesAndDisplays"] = desktop
    try write(external)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var expected = fixture()
    expected["AllSpacesAndDisplays"] = desktop
    try await assertDiskRecovery(restores: expected)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, expected as NSDictionary)
  }

  @MainActor
  func testCopiedDefaultFallbackReturnsToLinkedAfterNativeSelectionEnds() async throws {
    let linked = linkedDefault()
    let original: [String: Any] = [
      "AllSpacesAndDisplays": linked, "SystemDefault": linked,
      "Displays": ["one": linked], "Spaces": [String: Any](),
    ]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var copied = try readStore()
    copied["SystemDefault"] = (copied["Displays"] as? [String: Any])?["one"]
    try write(copied)
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testLegacyGlobalJournalWithoutAnOriginalDoesNotCreateAnEmptyOverride() async throws {
    let original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
    var saved = try XCTUnwrap(PropertyListSerialization.propertyList(
      from: Data(contentsOf: journal), format: nil) as? [[String: Any]])
    let index = try XCTUnwrap(saved.firstIndex { $0["path"] as? [String] == ["AllSpacesAndDisplays"] })
    saved[index].removeValue(forKey: "globalWasPresent")
    saved[index]["created"] = false
    try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
      .write(to: journal, options: .atomic)
    try await assertDiskRecovery(restores: original)
  }

  @MainActor
  func testDefaultLinkedSelectionsRecoverAfterReloadFailure() async throws {
    let linked = linkedDefault()
    let original: [String: Any] = [
      "AllSpacesAndDisplays": linked, "SystemDefault": linked,
      "Displays": ["one": linked], "Spaces": [String: Any](),
    ]
    try write(original)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { throw CocoaError(.executableRuntimeMismatch) })
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
    try await assertDiskRecovery(restores: original)
  }

  @MainActor
  func testOrphanedSpaceIdleRecoversFromDisplayAndPreservesDesktop() async throws {
    var original = fixture()
    var spaces = try XCTUnwrap(original["Spaces"] as? [String: [String: Any]])
    var space = try XCTUnwrap(spaces["space-a"])
    var displays = try XCTUnwrap(space["Displays"] as? [String: [String: Any]])
    displays["one"]?["Idle"] = choice(LockScreenConfiguration.extensionIdentifier)
    var fallback = node("default-a")
    fallback["Idle"] = choice(LockScreenConfiguration.extensionIdentifier)
    space["Default"] = fallback
    space["Displays"] = displays
    spaces["space-a"] = space
    original["Spaces"] = spaces
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    let restoredSpaces = try XCTUnwrap(try readStore()["Spaces"] as? [String: [String: Any]])
    let restored = try XCTUnwrap(restoredSpaces["space-a"])
    let restoredDisplays = try XCTUnwrap(restored["Displays"] as? [String: [String: Any]])
    let display = try XCTUnwrap(restoredDisplays["one"])
    XCTAssertEqual(provider(display, key: "Desktop"), "space-one-desktop")
    XCTAssertEqual(provider(display, key: "Idle"), "display-one-idle")
    let restoredFallback = try XCTUnwrap(restored["Default"] as? [String: Any])
    XCTAssertEqual(provider(restoredFallback, key: "Desktop"), "default-a-desktop")
    XCTAssertEqual(provider(restoredFallback, key: "Idle"), "system-idle")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testSystemCopiedSpaceDefaultRestoresAcrossRelaunch() async throws {
    let original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var copied = try readStore()
    var spaces = try XCTUnwrap(copied["Spaces"] as? [String: [String: Any]])
    var fallback = node("default-a")
    fallback["Desktop"] = choice(LockScreenConfiguration.extensionIdentifier)
    fallback["Idle"] = choice(LockScreenConfiguration.extensionIdentifier)
    spaces["space-a"]?["Default"] = fallback
    copied["Spaces"] = spaces
    try write(copied)
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  /// macOS copies the extension's selection into the fallbacks it reloads
  /// (SystemDefault, each Space's Default), and a Space created afterwards, a
  /// full-screen app's included, starts from those copies. Its nodes have no
  /// native choice left in the live store; the fallbacks' journaled originals
  /// still hold one, so the new Space must be taken over instead of turning the
  /// feature off, and restored to what those fallbacks had.
  @MainActor
  func testSpaceCreatedAfterSystemCopiedTheSelectionRestoresFromJournaledFallbacks() async throws {
    var original = fixture()
    // As on a Mac where another app sets only the global idle choice.
    original["AllSpacesAndDisplays"] = ["Idle": choice("another-app-idle"), "Type": "idle"]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])

    var copied = try readStore()
    let owned = try XCTUnwrap((copied["Displays"] as? [String: [String: Any]])?["one"])
    var system = try XCTUnwrap(copied["SystemDefault"] as? [String: Any])
    system["Desktop"] = owned["Desktop"]
    system["Idle"] = owned["Idle"]
    copied["SystemDefault"] = system
    var spaces = try XCTUnwrap(copied["Spaces"] as? [String: [String: Any]])
    var inherited = node("new-space")
    inherited["Desktop"] = owned["Desktop"]
    inherited["Idle"] = owned["Idle"]
    spaces["space-new"] = ["Default": inherited, "Displays": ["one": inherited]]
    copied["Spaces"] = spaces
    try write(copied)

    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])

    let restored = try readStore()
    XCTAssertEqual(
      restored["SystemDefault"] as? NSDictionary, original["SystemDefault"] as? NSDictionary)
    let newSpace = try XCTUnwrap((restored["Spaces"] as? [String: [String: Any]])?["space-new"])
    let newDefault = try XCTUnwrap(newSpace["Default"] as? [String: Any])
    XCTAssertEqual(provider(newDefault, key: "Desktop"), "system-desktop")
    XCTAssertEqual(provider(newDefault, key: "Idle"), "system-idle")
    let newDisplay = try XCTUnwrap((newSpace["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(provider(newDisplay, key: "Desktop"), "display-one-desktop")
    XCTAssertEqual(provider(newDisplay, key: "Idle"), "display-one-idle")
    XCTAssertEqual(newDisplay["Unrelated"] as? String, "new-space", "fields macOS set are kept")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// A full-screen app's Space on one display starts from macOS's copies of the extension's
  /// selection: its Default and the node of its own display, not the other displays'. It
  /// already shows the published revision everywhere, so taking it over must not write the
  /// store: every write restarts WallpaperAgent, which reloads the wallpaper and the menu
  /// bar's tint on every display. Turning off still restores it, and the next revision takes
  /// over the displays it skipped.
  @MainActor
  func testNewSpaceAlreadyShowingThePublishedRevisionIsTakenOverWithoutReloading() async throws {
    for copiesOwnDisplay in [true, false] {
      for saver in [true, false] {
        let label = "copiesOwnDisplay=\(copiesOwnDisplay) saver=\(saver)"
        try? FileManager.default.removeItem(at: journal)
        try write(fixture())
        var reloads = 0
        let selection = LockScreenWallpaperSelection(
          storeURL: store, journalURL: journal, reload: { reloads += 1 })
        let displays: Set<String> = ["one", "two"]
        let saverDisplays: Set<String> = saver ? displays : []
        try await selection.synchronize(desktopDisplays: displays, screenSaverDisplays: saverDisplays, revision: "first")
        XCTAssertEqual(reloads, 1, label)

        let copied = try createFullScreenSpace(copyingOwnDisplay: copiesOwnDisplay, saver: saver)
        for _ in 0..<2 {
          try await selection.synchronize(desktopDisplays: displays, screenSaverDisplays: saverDisplays, revision: "first")
          XCTAssertEqual(reloads, 1, "A Space that already shows the published revision must not reload WallpaperAgent, \(label)")
          XCTAssertEqual(try readStore() as NSDictionary, copied as NSDictionary, label)
        }

        // A new revision is written to the Space's displays along with every other node.
        try await selection.synchronize(desktopDisplays: displays, screenSaverDisplays: saverDisplays, revision: "second")
        XCTAssertEqual(reloads, 2, label)
        let full = try XCTUnwrap((try readStore()["Spaces"] as? [String: [String: Any]])?["space-full"])
        let fullDisplays = try XCTUnwrap(full["Displays"] as? [String: [String: Any]])
        for display in displays.sorted() {
          let value = try XCTUnwrap(fullDisplays[display]?["Desktop"] as? [String: Any])
          let choices = try XCTUnwrap((value["Content"] as? [String: Any])?["Choices"] as? [[String: Any]])
          XCTAssertEqual(choices.first?["Configuration"] as? Data, Data("current:second".utf8), "\(display) \(label)")
        }

        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
        try assertFullScreenSpaceRestored(copiedOwnDisplay: copiesOwnDisplay, saver: saver, label: label)
      }
    }
  }

  /// Writes the store as macOS leaves it after a full-screen app opens on display one while the
  /// app owns both displays: the fallbacks it reloads and the new Space hold copies of display
  /// one's choice in the modes that are on. Returns that store.
  private func createFullScreenSpace(copyingOwnDisplay: Bool, saver: Bool) throws -> [String: Any] {
    var copied = try readStore()
    let owned = try XCTUnwrap((copied["Displays"] as? [String: [String: Any]])?["one"])
    var system = try XCTUnwrap(copied["SystemDefault"] as? [String: Any])
    var inherited = node("full-screen")
    for key in saver ? ["Desktop", "Idle"] : ["Desktop"] {
      system[key] = owned[key]
      inherited[key] = owned[key]
    }
    copied["SystemDefault"] = system
    let ownDisplay: [String: Any] = copyingOwnDisplay ? ["one": inherited] : [:]
    var spaces = try XCTUnwrap(copied["Spaces"] as? [String: [String: Any]])
    spaces["space-full"] = ["Default": inherited, "Displays": ownDisplay]
    copied["Spaces"] = spaces
    try write(copied)
    return copied
  }

  /// The store after turning off: the fixture as it was, and the Space from
  /// `createFullScreenSpace` back on the native choices its fallbacks had, without the nodes
  /// only the app created.
  private func assertFullScreenSpaceRestored(copiedOwnDisplay: Bool, saver: Bool, label: String) throws {
    let original = fixture()
    let restored = try readStore()
    XCTAssertEqual(restored["SystemDefault"] as? NSDictionary, original["SystemDefault"] as? NSDictionary, label)
    XCTAssertEqual(restored["Displays"] as? NSDictionary, original["Displays"] as? NSDictionary, label)
    let restoredSpaces = try XCTUnwrap(restored["Spaces"] as? [String: [String: Any]])
    let originalSpaces = try XCTUnwrap(original["Spaces"] as? [String: [String: Any]])
    XCTAssertEqual(restoredSpaces["space-a"] as NSDictionary?, originalSpaces["space-a"] as NSDictionary?, label)
    let newSpace = try XCTUnwrap(restoredSpaces["space-full"])
    let newDefault = try XCTUnwrap(newSpace["Default"] as? [String: Any])
    XCTAssertEqual(provider(newDefault, key: "Desktop"), "system-desktop", label)
    XCTAssertEqual(provider(newDefault, key: "Idle"), saver ? "system-idle" : "full-screen-idle", label)
    let newDisplays = newSpace["Displays"] as? [String: [String: Any]] ?? [:]
    if copiedOwnDisplay {
      let own = try XCTUnwrap(newDisplays["one"])
      XCTAssertEqual(provider(own, key: "Desktop"), "display-one-desktop", label)
      XCTAssertEqual(provider(own, key: "Idle"), saver ? "display-one-idle" : "full-screen-idle", label)
      XCTAssertEqual(own["Unrelated"] as? String, "full-screen", "fields macOS set are kept, \(label)")
    } else {
      XCTAssertNil(newDisplays["one"], "a node only the app created is removed, \(label)")
    }
    XCTAssertNil(newDisplays["two"], "a node only the app created is removed, \(label)")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path), label)
  }

  /// A node the app would write for a mode that is on also holds the native choice of the mode
  /// that is off. When a Space's fallback has the extension in that other mode, leaving the node
  /// out would show the extension there, so the Space is still written.
  @MainActor
  func testNewSpaceFallingBackToTheExtensionInAModeThatIsOffIsStillWritten() async throws {
    try write(fixture())
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "first")
    XCTAssertEqual(reloads, 1)

    var copied = try readStore()
    let owned = try XCTUnwrap((copied["Displays"] as? [String: [String: Any]])?["one"])
    var inherited = node("full-screen")
    inherited["Desktop"] = owned["Desktop"]
    inherited["Idle"] = owned["Desktop"]
    var spaces = try XCTUnwrap(copied["Spaces"] as? [String: [String: Any]])
    spaces["space-full"] = ["Default": inherited, "Displays": [String: Any]()]
    copied["Spaces"] = spaces
    try write(copied)

    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "first")
    XCTAssertEqual(reloads, 2)
    let written = try readStore()
    let full = try XCTUnwrap((written["Spaces"] as? [String: [String: Any]])?["space-full"])
    let display = try XCTUnwrap((full["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(provider(display, key: "Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(provider(display, key: "Idle"), "display-one-idle")
  }

  /// A Space created after the last check while the feature was on was never
  /// journaled. Turning the feature off must still give it back its native
  /// choices rather than leave it pointing at the extension.
  @MainActor
  func testSpaceCreatedJustBeforeTurningOffIsRestoredToo() async throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = ["Idle": choice("another-app-idle"), "Type": "idle"]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])

    var copied = try readStore()
    let owned = try XCTUnwrap((copied["Displays"] as? [String: [String: Any]])?["one"])
    var system = try XCTUnwrap(copied["SystemDefault"] as? [String: Any])
    system["Desktop"] = owned["Desktop"]
    system["Idle"] = owned["Idle"]
    copied["SystemDefault"] = system
    var spaces = try XCTUnwrap(copied["Spaces"] as? [String: [String: Any]])
    var inherited = node("new-space")
    inherited["Desktop"] = owned["Desktop"]
    inherited["Idle"] = owned["Idle"]
    spaces["space-new"] = ["Default": inherited, "Displays": ["one": inherited]]
    copied["Spaces"] = spaces
    try write(copied)

    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])

    let restored = try readStore()
    XCTAssertEqual(
      restored["SystemDefault"] as? NSDictionary, original["SystemDefault"] as? NSDictionary)
    let newSpace = try XCTUnwrap((restored["Spaces"] as? [String: [String: Any]])?["space-new"])
    let newDefault = try XCTUnwrap(newSpace["Default"] as? [String: Any])
    XCTAssertEqual(provider(newDefault, key: "Desktop"), "system-desktop")
    XCTAssertEqual(provider(newDefault, key: "Idle"), "system-idle")
    let newDisplay = try XCTUnwrap((newSpace["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(provider(newDisplay, key: "Desktop"), "display-one-desktop")
    XCTAssertEqual(provider(newDisplay, key: "Idle"), "display-one-idle")
    XCTAssertEqual(newDisplay["Unrelated"] as? String, "new-space", "fields macOS set are kept")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// WallpaperAgent can save the store it loaded before a restore over that restore. The
  /// extension is then back everywhere, its fallbacks included, with the journal pruned; the
  /// next activation must take it back with the originals it had, not fail for want of one.
  @MainActor
  func testSelectionWallpaperAgentSavesOverARestoreIsTakenBackWithItsOriginals() async throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = ["Idle": choice("another-app-idle"), "Type": "idle"]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "published-revision")
    var copied = try readStore()
    let owned = try XCTUnwrap((copied["Displays"] as? [String: [String: Any]])?["one"])
    var system = try XCTUnwrap(copied["SystemDefault"] as? [String: Any])
    system["Desktop"] = owned["Desktop"]
    system["Idle"] = owned["Idle"]
    copied["SystemDefault"] = system
    try write(copied)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "published-revision")
    let stale = try Data(contentsOf: store)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    try stale.write(to: store, options: .atomic)

    let relaunched = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await relaunched.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "published-revision")
    try await relaunched.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testArchivedOriginalsRecoverAtStartupWithoutALiveJournal() async throws {
    let original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(
      desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "old-process")
    let stale = try Data(contentsOf: store)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    try stale.write(to: store, options: .atomic)

    let relaunched = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await relaunched.recover()

    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testRevisionedOrphansRecoverWithSystemPictureWithoutOverwritingOtherChoices() async throws {
    let picture = root.appendingPathComponent("system.heic")
    try Data("system picture".utf8).write(to: picture)
    let link = root.appendingPathComponent("DefaultDesktop.heic")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: picture)
    var orphan = choice(LockScreenConfiguration.extensionIdentifier)
    var content = try XCTUnwrap(orphan["Content"] as? [String: Any])
    content["Choices"] = [["Provider": LockScreenConfiguration.extensionIdentifier,
                            "Configuration": Data("current:old-process".utf8)]]
    orphan["Content"] = content
    var original = fixture()
    original["AllSpacesAndDisplays"] = ["Type": "desktop", "Desktop": orphan]
    var system = node("system")
    system["Desktop"] = orphan
    original["SystemDefault"] = system
    var display = node("display-one")
    display["Desktop"] = orphan
    original["Displays"] = ["one": display, "two": node("external")]
    original["Spaces"] = ["space-a": ["Default": display, "Displays": ["one": display]]]
    try write(original)
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 }, systemDefaultPicture: link)

    try await selection.recover()

    let restored = try readStore()
    let restoredDisplays = try XCTUnwrap(restored["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(restoredDisplays["two"] as? NSDictionary, node("external") as NSDictionary)
    let one = try XCTUnwrap(restoredDisplays["one"])
    XCTAssertEqual(provider(one, key: "Desktop"), "com.apple.wallpaper.choice.image")
    XCTAssertEqual(one["Idle"] as? NSDictionary, display["Idle"] as? NSDictionary)
    let desktop = try XCTUnwrap(one["Desktop"] as? [String: Any])
    let choices = try XCTUnwrap((desktop["Content"] as? [String: Any])?["Choices"] as? [[String: Any]])
    let data = try XCTUnwrap(choices.first?["Configuration"] as? Data)
    let configuration = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    XCTAssertEqual((configuration["url"] as? [String: String])?["relative"], picture.absoluteString)
    let global = try XCTUnwrap(restored["AllSpacesAndDisplays"] as? [String: Any])
    XCTAssertEqual(provider(global, key: "Desktop"), "com.apple.wallpaper.choice.image")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    XCTAssertEqual(reloads, 1)

    try await selection.recover()
    XCTAssertEqual(try readStore() as NSDictionary, restored as NSDictionary)
    XCTAssertEqual(reloads, 1, "A recovered store must not be rewritten or reloaded again")
  }

  @MainActor
  func testOrphanRecoveryPrefersSurvivingChoicesAndLeavesManualSelectionAlone() async throws {
    var orphan = choice(LockScreenConfiguration.extensionIdentifier)
    orphan["Content"] = ["Choices": [["Provider": LockScreenConfiguration.extensionIdentifier,
                                        "Configuration": Data("current:old-process".utf8)]]]
    var display = node("display-one")
    display["Desktop"] = orphan
    var original = fixture()
    original["Displays"] = ["one": display, "two": ["Type": "individual",
      "Desktop": choice(LockScreenConfiguration.extensionIdentifier), "Idle": choice("manual-idle")]]
    original["Spaces"] = [String: Any]()
    try write(original)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {},
      systemDefaultPicture: root.appendingPathComponent("missing.heic"))

    try await selection.recover()

    let displays = try XCTUnwrap(try readStore()["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(provider(try XCTUnwrap(displays["one"]), key: "Desktop"), "system-desktop")
    XCTAssertEqual(displays["two"] as? NSDictionary,
      (original["Displays"] as? [String: [String: Any]])?["two"] as? NSDictionary)
  }

  @MainActor
  func testOrphanRecoveryWithoutAnyFallbackPreservesStoreAndJournal() async throws {
    var orphan = choice(LockScreenConfiguration.extensionIdentifier)
    orphan["Content"] = ["Choices": [["Provider": LockScreenConfiguration.extensionIdentifier,
                                        "Configuration": Data("current:old-process".utf8)]]]
    let original: [String: Any] = ["SystemDefault": [String: Any](), "Spaces": [String: Any](),
      "Displays": ["one": ["Type": "individual", "Desktop": orphan, "Idle": choice("system-idle")]]]
    try write(original)
    let before = try Data(contentsOf: store)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { XCTFail("Failed recovery must not reload") },
      systemDefaultPicture: root.appendingPathComponent("missing.heic"))

    await XCTAssertThrowsErrorAsync(try await selection.recover())

    XCTAssertEqual(try Data(contentsOf: store), before)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testOrphanRecoveryJournalsDefaultBeforeWritingAndSurvivesReloadFailure() async throws {
    let picture = root.appendingPathComponent("system.heic")
    try Data("system picture".utf8).write(to: picture)
    let orphan: [String: Any] = ["Content": ["Choices": [[
      "Provider": LockScreenConfiguration.extensionIdentifier,
      "Configuration": Data("current:old-process".utf8),
    ]]]]
    let original: [String: Any] = ["SystemDefault": [String: Any](), "Spaces": [String: Any](),
      "Displays": ["one": ["Type": "individual", "Desktop": orphan, "Idle": choice("system-idle")]]]
    try write(original)
    let before = try Data(contentsOf: store)
    var rejectJournal = true
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: { throw CocoaError(.fileReadUnknown) },
      persistJournal: { url, data in
        if rejectJournal { throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertEqual(try Data(contentsOf: self.store), before,
          "The replacement must be recoverable before changing the system store")
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
      }, systemDefaultPicture: picture)
    await XCTAssertThrowsErrorAsync(try await selection.recover())
    XCTAssertEqual(try Data(contentsOf: store), before)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))

    rejectJournal = false
    await XCTAssertThrowsErrorAsync(try await selection.recover())
    XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    let recovered = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {},
      systemDefaultPicture: root.appendingPathComponent("unavailable.heic"))
    try await recovered.recover()

    let display = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(provider(display, key: "Desktop"), "com.apple.wallpaper.choice.image")
    XCTAssertEqual(provider(display, key: "Idle"), "system-idle")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// A manual provider choice is not an old WallpaperAgent snapshot: it must use the
  /// current system fallback instead of adopting an obsolete archived original.
  @MainActor
  func testManualProviderSelectionDoesNotReadoptAnArchivedOriginal() async throws {
    for field in ["Desktop", "Idle"] {
      let desktops: Set<String> = field == "Desktop" ? ["one"] : []
      let savers: Set<String> = field == "Idle" ? ["one"] : []
      var original = fixture()
      original["Spaces"] = [String: Any]()
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(
        desktopDisplays: desktops, screenSaverDisplays: savers, revision: "old-revision")
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])

      var changed = original
      let fallback = node("new-system")
      changed["SystemDefault"] = fallback
      var display = node("new-display")
      var manual = choice(LockScreenConfiguration.extensionIdentifier)
      var content = try XCTUnwrap(manual["Content"] as? [String: Any])
      var choices = try XCTUnwrap(content["Choices"] as? [[String: Any]])
      choices[0]["Configuration"] = Data("current".utf8)
      content["Choices"] = choices
      manual["Content"] = content
      display[field] = manual
      changed["Displays"] = ["one": display]
      try write(changed)

      let relaunched = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await relaunched.synchronize(
        desktopDisplays: desktops, screenSaverDisplays: savers, revision: "new-revision")
      try await relaunched.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      display[field] = fallback[field]
      changed["Displays"] = ["one": display]
      XCTAssertEqual(try readStore() as NSDictionary, changed as NSDictionary, field)
    }
  }

  @MainActor
  func testPartialRestoreStaleSaveRecoversWhileOtherModeRemainsActive() async throws {
    for remainingSaver in [false, true] {
      var original = fixture()
      original["AllSpacesAndDisplays"] = node("global")
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
      let stale = try Data(contentsOf: store)
      let desktops: Set<String> = remainingSaver ? [] : ["one"]
      let savers: Set<String> = remainingSaver ? ["one"] : []
      try await selection.synchronize(desktopDisplays: desktops, screenSaverDisplays: savers, revision: "one")
      let expected = try readStore()
      try stale.write(to: store, options: .atomic)
      try await selection.synchronize(desktopDisplays: desktops, screenSaverDisplays: savers, revision: "one")
      // Selection timestamps may change; compare the restored field and global choices.
      let actual = try readStore()
      let field = remainingSaver ? "Desktop" : "Idle"
      let display = try XCTUnwrap((actual["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(display, key: field), "display-one-" + field.lowercased())
      XCTAssertEqual(actual["AllSpacesAndDisplays"] as? NSDictionary,
        expected["AllSpacesAndDisplays"] as? NSDictionary)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    }
  }

  @MainActor
  func testPartialRestoreArchiveSurvivesFinalRestoreAndRelaunch() async throws {
    for remainingSaver in [false, true] {
      let original = fixture()
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
      let stale = try Data(contentsOf: store)
      try await selection.synchronize(desktopDisplays: remainingSaver ? [] : ["one"],
        screenSaverDisplays: remainingSaver ? ["one"] : [], revision: "one")
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      try stale.write(to: store, options: .atomic)
      let relaunched = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await relaunched.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "relaunched")
      try await relaunched.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    }
  }

  @MainActor
  func testPartialRestorePreservesNewChoicesAndRepeatedTogglesUseLatestOriginal() async throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = node("global")
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    var external = try readStore()
    var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
    displays["one"]?["Idle"] = choice("latest-idle")
    external["Displays"] = displays
    external["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": choice("latest-global-idle")]
    try write(external)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
    for index in 0..<3 {
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both-\(index)")
      let stale = try Data(contentsOf: store)
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop-\(index)")
      try stale.write(to: store, options: .atomic)
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop-\(index)")
      let current = try readStore()
      let display = try XCTUnwrap((current["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(display, key: "Idle"), "latest-idle")
      let global = try XCTUnwrap(current["AllSpacesAndDisplays"] as? [String: Any])
      XCTAssertEqual(provider(global, key: "Idle"), "latest-global-idle")
    }
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    var expected = original
    var expectedDisplays = try XCTUnwrap(expected["Displays"] as? [String: [String: Any]])
    expectedDisplays["one"]?["Idle"] = choice("latest-idle")
    expected["Displays"] = expectedDisplays
    var global = node("global")
    global["Idle"] = choice("latest-global-idle")
    global.removeValue(forKey: "Unrelated")
    expected["AllSpacesAndDisplays"] = global
    XCTAssertEqual(try readStore() as NSDictionary, expected as NSDictionary)
  }

  @MainActor
  func testPartialRestorePreservesLinkedAndInheritedBaselines() async throws {
    for inherited in [false, true] {
      var original = fixture()
      if inherited {
        original["Displays"] = [String: Any]()
        original["Spaces"] = ["space-a": ["Default": node("default-a"), "Displays": [String: Any]()]]
      } else {
        var linked = choice("default")
        linked["Unrelated"] = "linked choice"
        original["Displays"] = ["one": ["Type": "linked", "Linked": linked, "Unrelated": "keep"]]
        original["Spaces"] = [String: Any]()
        original["AllSpacesAndDisplays"] = ["Type": "linked", "Linked": linked]
      }
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
      let stale = try Data(contentsOf: store)
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
      try stale.write(to: store, options: .atomic)
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    }
  }

  @MainActor
  func testPartialArchiveWriteFailureKeepsRecoveryUnionAndRetryIsQuietOnceSettled() async throws {
    let original = fixture()
    try write(original)
    var failArchive = true
    var archiveWrites = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {},
      persistArchive: { url, data in
        if failArchive { throw CocoaError(.fileWriteOutOfSpace) }
        archiveWrites += 1
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
    let union = try Data(contentsOf: journal)
    let stale = try Data(contentsOf: store)
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(
      desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop"))
    XCTAssertEqual(try Data(contentsOf: journal), union)
    // Even if WallpaperAgent overwrites the successful store restore before retry, the
    // journal on disk still has both originals and a fresh instance can recover them.
    try stale.write(to: store, options: .atomic)
    try await assertDiskRecovery(restores: original)
    failArchive = false
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    let count = archiveWrites
    for _ in 0..<3 {
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    }
    XCTAssertEqual(archiveWrites, count)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testReadoptedPartialFieldsAreJournaledBeforeReloadAndRecoverAfterFailure() async throws {
    let original = fixture()
    try write(original)
    var failReload = false
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {
      if failReload {
        let saved = try XCTUnwrap(PropertyListSerialization.propertyList(
          from: Data(contentsOf: self.journal), format: nil) as? [[String: Any]])
        let display = try XCTUnwrap(saved.first { $0["path"] as? [String] == ["Displays", "one"] })
        XCTAssertEqual(Set(try XCTUnwrap(display["fields"] as? [String])), ["Desktop", "Idle"])
        throw CocoaError(.executableRuntimeMismatch)
      }
    })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
    let stale = try Data(contentsOf: store)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    try stale.write(to: store, options: .atomic)
    failReload = true
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(
      desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop"))
    try await assertDiskRecovery(restores: original)
  }

  @MainActor
  func testPartialArchiveDoesNotReplaceManualOrNewGlobalChoices() async throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = node("global")
    original["Spaces"] = [String: Any]()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
    let stale = try readStore()
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"], revision: "idle")
    var external = stale
    external["AllSpacesAndDisplays"] = ["Type": "desktop", "Desktop": choice("new-global-desktop")]
    var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
    let manual: [String: Any] = ["Content": ["Choices": [[
      "Provider": LockScreenConfiguration.extensionIdentifier, "Configuration": Data("current".utf8)
    ]]]]
    displays["one"]?["Desktop"] = manual
    external["Displays"] = displays
    try write(external)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"], revision: "idle")
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    let restored = try readStore()
    let display = try XCTUnwrap((restored["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(display["Desktop"] as? NSDictionary, manual as NSDictionary)
    let global = try XCTUnwrap(restored["AllSpacesAndDisplays"] as? [String: Any])
    XCTAssertEqual(provider(global, key: "Desktop"), "new-global-desktop")
    XCTAssertEqual(provider(global, key: "Idle"), "global-idle")
  }

  @MainActor
  func testReadoptionPreservesNewerGlobalBaselineIncludingAbsentChoices() async throws {
    for field in ["Desktop", "Idle"] {
      for hasNewChoice in [false, true] {
        var original = fixture()
        original["AllSpacesAndDisplays"] = node("old-global")
        try write(original)
        let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
        try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "old")
        let stale = try Data(contentsOf: store)
        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])

        var newer = node("old-global")
        newer[field] = hasNewChoice ? choice("new-global") : nil
        if !hasNewChoice { newer["Type"] = field == "Desktop" ? "idle" : "desktop" }
        original["AllSpacesAndDisplays"] = newer
        try write(original)
        let desktops: Set<String> = field == "Idle" ? ["one"] : []
        let savers: Set<String> = field == "Desktop" ? ["one"] : []
        try await selection.synchronize(desktopDisplays: desktops, screenSaverDisplays: savers, revision: "new")
        try stale.write(to: store, options: .atomic)
        try await selection.synchronize(desktopDisplays: desktops, screenSaverDisplays: savers, revision: "new")

        let global = try readStore()["AllSpacesAndDisplays"] as? [String: Any]
        XCTAssertEqual(global?[field] as? NSDictionary, newer[field] as? NSDictionary)
        try await assertDiskRecovery(restores: original)
        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
        XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
      }
    }
  }

  @MainActor
  func testArchiveDropsRemovedSpaceHistoryAndKeepsPresentDisplayOriginals() async throws {
    var original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    var current = try readStore()
    current["Spaces"] = [String: Any]()
    try write(current)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    let archive = journal.deletingLastPathComponent().appendingPathComponent("restored-" + journal.lastPathComponent)
    let saved = try XCTUnwrap(PropertyListSerialization.propertyList(
      from: Data(contentsOf: archive), format: nil) as? [[String: Any]])
    XCTAssertFalse(saved.contains { ($0["path"] as? [String])?.first == "Spaces" })
    let display = try XCTUnwrap(saved.first { $0["path"] as? [String] == ["Displays", "one"] })
    XCTAssertEqual(Set(try XCTUnwrap(display["fields"] as? [String])), ["Desktop", "Idle"])
    original["Spaces"] = [String: Any]()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testFailedReadoptionUnionWriteIsRetriedBeforeStoreWrite() async throws {
    try write(fixture())
    var failNextUnion = false
    var checkUnion = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        if checkUnion {
          let saved = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: self.journal), format: nil) as? [[String: Any]])
          let display = try XCTUnwrap(saved.first { $0["path"] as? [String] == ["Displays", "one"] })
          XCTAssertEqual(Set(try XCTUnwrap(display["fields"] as? [String])), ["Desktop", "Idle"])
        }
      },
      persistJournal: { url, data in
        if failNextUnion {
          failNextUnion = false
          throw CocoaError(.fileWriteOutOfSpace)
        }
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "both")
    let stale = try Data(contentsOf: store)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
    try stale.write(to: store, options: .atomic)
    failNextUnion = true
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(
      desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop"))
    XCTAssertEqual(try Data(contentsOf: store), stale)
    checkUnion = true
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "desktop")
  }

  @MainActor
  func testOrphanWithoutNativeFallbackDoesNotChangeStore() async throws {
    var original = fixture()
    original["SystemDefault"] = [:] as [String: Any]
    original["AllSpacesAndDisplays"] = [:] as [String: Any]
    original["Spaces"] = [:] as [String: Any]
    var display = node("display-one")
    display["Idle"] = choice(LockScreenConfiguration.extensionIdentifier)
    original["Displays"] = ["one": display]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testUnchangedJournalIsNotRewrittenForRepeatedOrRevisionOnlySynchronization() async throws {
    let original = fixture()
    try write(original)
    var writes = 0
    var removes = 0
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        if data == nil { removes += 1 } else { writes += 1 }
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "first")
    let journalBytes = try Data(contentsOf: journal)
    let firstStore = try Data(contentsOf: store)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "first")
    XCTAssertEqual(try Data(contentsOf: store), firstStore)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "second")
    XCTAssertNotEqual(try Data(contentsOf: store), firstStore)
    XCTAssertEqual(try Data(contentsOf: journal), journalBytes)
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(reloads, 2)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(removes, 1)
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testExpansionFailureCannotCommitStoreAndRetryKeepsBothOriginals() async throws {
    let original = fixture()
    try write(original)
    var failExpansion = false
    var writes = 0
    var reloads = 0
    var storeBeforeCommit = try Data(contentsOf: store)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.journal.path))
        XCTAssertNotEqual(try Data(contentsOf: self.store), storeBeforeCommit)
        reloads += 1
      },
      persistJournal: { url, data in
        XCTAssertEqual(try Data(contentsOf: self.store), storeBeforeCommit)
        if failExpansion { throw CocoaError(.fileWriteOutOfSpace) }
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        writes += 1
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    storeBeforeCommit = try Data(contentsOf: store)
    let firstJournal = try Data(contentsOf: journal)
    failExpansion = true
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"]))
    XCTAssertEqual(try Data(contentsOf: store), storeBeforeCommit)
    XCTAssertEqual(try Data(contentsOf: journal), firstJournal)
    XCTAssertEqual(reloads, 1)
    try await assertDiskRecovery(restores: original)
    failExpansion = false
    try await selection.synchronize(desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"])
    XCTAssertEqual(writes, 2)
    XCTAssertEqual(reloads, 2)
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testConcurrentStoreChangeRetainsUnionWithoutOverwritingExternalBytes() async throws {
    var external = fixture()
    try write(external)
    external["Unrelated"] = "concurrent external update"
    var reloads = 0
    var writes = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        writes += 1
        external["Unrelated"] = "concurrent external update \(writes)"
        try self.write(external)
      })
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])) {
      XCTAssertEqual(($0 as? LockScreenWallpaperFailure)?.reason, .transient)
    }
    XCTAssertEqual(writes, 3, "A continually changing store must exhaust a bounded number of attempts")
    XCTAssertEqual(reloads, 0)
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
    XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  /// WallpaperAgent writes its store in bursts; an attempt that lost that race wrote nothing, so
  /// the next one takes the displays over rather than reporting a change made outside the app.
  @MainActor
  func testConcurrentStoreChangeRetriesWithinTheSameSynchronization() async throws {
    var external = fixture()
    try write(external)
    external["Unrelated"] = "concurrent external update"
    var raced = false
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        if !raced {
          raced = true
          try self.write(external)
        }
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    XCTAssertEqual(reloads, 1)
    let taken = try readStore()
    let display = try XCTUnwrap((taken["Displays"] as? [String: Any])?["one"] as? [String: Any])
    XCTAssertEqual(provider(display, key: "Desktop"), LockScreenConfiguration.extensionIdentifier)
    XCTAssertEqual(taken["Unrelated"] as? String, "concurrent external update")
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
  }

  @MainActor
  func testTwoStoreRacesRecomputeNewSpacesAndTheirRestorationOriginals() async throws {
    var external = fixture()
    try write(external)
    var writes = 0
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        writes += 1
        guard writes <= 2 else { return }
        var spaces = try XCTUnwrap(external["Spaces"] as? [String: Any])
        spaces["new-space-\(writes)"] = [
          "Default": self.node("new-default-\(writes)"),
          "Displays": ["one": self.node("new-display-\(writes)")],
        ]
        external["Spaces"] = spaces
        var displays = try XCTUnwrap(external["Displays"] as? [String: Any])
        displays["one"] = self.node("latest-choice-\(writes)")
        external["Displays"] = displays
        try self.write(external)
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    XCTAssertEqual(writes, 3)
    XCTAssertEqual(reloads, 1, "Only the successful store write may reload WallpaperAgent")
    let spaces = try XCTUnwrap(try readStore()["Spaces"] as? [String: [String: Any]])
    for name in ["new-space-1", "new-space-2"] {
      let displays = try XCTUnwrap(spaces[name]?["Displays"] as? [String: [String: Any]])
      XCTAssertEqual(provider(try XCTUnwrap(displays["one"]), key: "Desktop"),
        LockScreenConfiguration.extensionIdentifier)
    }
    try await assertDiskRecovery(restores: external)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
  }

  @MainActor
  func testRetryStillRefusesAUserChangeToAnAlreadyOwnedField() async throws {
    let original = fixture()
    try write(original)
    var race = false
    var reloads = 0
    var external: [String: Any] = [:]
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        guard race else { return }
        external = try self.readStore()
        var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
        displays["one"]?["Desktop"] = self.choice("new-user-choice")
        external["Displays"] = displays
        try self.write(external)
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    race = true
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(
      desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"])) {
      XCTAssertEqual(($0 as? LockScreenWallpaperFailure)?.reason, .general)
    }
    XCTAssertEqual(reloads, 1)
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
    var restored = original
    var displays = try XCTUnwrap(restored["Displays"] as? [String: [String: Any]])
    displays["one"]?["Desktop"] = choice("new-user-choice")
    restored["Displays"] = displays
    try await assertDiskRecovery(restores: restored)
  }

  @MainActor
  func testCancellationAfterAStoreRaceDoesNotWriteOrReload() async throws {
    var external = fixture()
    try write(external)
    external["Unrelated"] = "concurrent external update"
    var writes = 0
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        writes += 1
        try self.write(external)
        withUnsafeCurrentTask { $0?.cancel() }
      })
    let operation = Task {
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    }
    await XCTAssertThrowsErrorAsync(try await operation.value) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(reloads, 0)
    XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
    try await assertDiskRecovery(restores: external)
  }

  @MainActor
  func testRestoreRecomputesAfterAConcurrentWriteBeforeHandingBackTheDesktop() async throws {
    let original = fixture()
    try write(original)
    var raceOnRestore = false
    var raced = false
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        if raceOnRestore && !raced {
          raced = true
          var current = try self.readStore()
          current["Unrelated"] = "concurrent restore update"
          try self.write(current)
        }
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var selected = try readStore()
    var spaces = try XCTUnwrap(selected["Spaces"] as? [String: Any])
    spaces["created-before-restore"] = ["Displays": try XCTUnwrap(selected["Displays"])]
    selected["Spaces"] = spaces
    try write(selected)
    raceOnRestore = true
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertTrue(raced)
    XCTAssertEqual(reloads, 2)
    var expected = original
    var restoredSpaces = try XCTUnwrap(expected["Spaces"] as? [String: Any])
    restoredSpaces["created-before-restore"] = ["Displays": try XCTUnwrap(original["Displays"])]
    expected["Spaces"] = restoredSpaces
    expected["Unrelated"] = "concurrent restore update"
    XCTAssertEqual(try readStore() as NSDictionary, expected as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testReloadRetryUsesPersistedUnionWithoutRewritingIt() async throws {
    let original = fixture()
    try write(original)
    var failReload = true
    var writes = 0
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: {
        reloads += 1
        if failReload {
          throw LockScreenWallpaperFailure(message: "agent relaunching", reason: .transient)
        }
      },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        writes += 1
      })
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
    XCTAssertEqual(reloads, 1, "A transient reload failure must leave the committed store for the caller to retry")
    let committedStore = try Data(contentsOf: store)
    let committedJournal = try Data(contentsOf: journal)
    try await assertDiskRecovery(restores: original)
    failReload = false
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    XCTAssertEqual(reloads, 2)
    XCTAssertEqual(writes, 1)
    XCTAssertEqual(try Data(contentsOf: store), committedStore)
    XCTAssertEqual(try Data(contentsOf: journal), committedJournal)
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testPruneFailureKeepsRecoveryUnionOnDisk() async throws {
    let original = fixture()
    try write(original)
    var failPrune = false
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        if failPrune {
          XCTAssertEqual(reloads, 2, "Prune must follow the successful store reload")
          throw CocoaError(.fileWriteOutOfSpace)
        }
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
      })
    try await selection.synchronize(desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"])
    let union = try Data(contentsOf: journal)
    failPrune = true
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: ["two"], screenSaverDisplays: ["two"]))
    XCTAssertEqual(try Data(contentsOf: journal), union)
    let displays = try XCTUnwrap(try readStore()["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(provider(try XCTUnwrap(displays["one"]), key: "Idle"), "display-one-idle")
    XCTAssertEqual(
      provider(try XCTUnwrap(displays["two"]), key: "Idle"),
      LockScreenConfiguration.extensionIdentifier)
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testRemoveFailureRetainsMemoryAndDiskUntilRetrySucceeds() async throws {
    let original = fixture()
    try write(original)
    var failRemove = true
    var removeAttempts = 0
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        if data == nil {
          removeAttempts += 1
          XCTAssertEqual(try self.readStore() as NSDictionary, original as NSDictionary)
          if failRemove { throw CocoaError(.fileWriteNoPermission) }
        }
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    let union = try Data(contentsOf: journal)
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: []))
    XCTAssertEqual(try Data(contentsOf: journal), union)
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    try await assertDiskRecovery(restores: original)
    failRemove = false
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(removeAttempts, 2)
    XCTAssertEqual(reloads, 2, "Retrying journal removal alone must not reload the store")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testNewAndDisappearingSpacesAreReconciledWithUnchangedInputs() async throws {
    try write(fixture())
    var writes = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {},
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        if data != nil { writes += 1 }
      })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "same")
    var changed = try readStore()
    var spaces = try XCTUnwrap(changed["Spaces"] as? [String: Any])
    spaces["space-b"] = ["Default": node("new-default"), "Displays": [String: Any]()]
    changed["Spaces"] = spaces
    try write(changed)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "same")
    XCTAssertEqual(writes, 2)
    var selected = try readStore()
    var selectedSpaces = try XCTUnwrap(selected["Spaces"] as? [String: [String: Any]])
    let newDisplays = try XCTUnwrap(selectedSpaces["space-b"]?["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(
      provider(try XCTUnwrap(newDisplays["one"]), key: "Idle"),
      LockScreenConfiguration.extensionIdentifier)
    selectedSpaces.removeValue(forKey: "space-a")
    selected["Spaces"] = selectedSpaces
    try write(selected)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "same")
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    let restoredSpaces = try XCTUnwrap(try readStore()["Spaces"] as? [String: [String: Any]])
    XCTAssertNil(restoredSpaces["space-a"])
    XCTAssertEqual(
      restoredSpaces["space-b"]?["Default"] as? NSDictionary, node("new-default") as NSDictionary)
    XCTAssertTrue(
      try XCTUnwrap(restoredSpaces["space-b"]?["Displays"] as? [String: Any]).isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testUnrelatedStoreWritesNeverRewriteJournaledBaselines() async throws {
    // A suppressed global override, a separated linked display and a synthesized
    // Space display each journal a multi-key baseline.
    var original = fixture()
    original["AllSpacesAndDisplays"] = [
      "Type": "individual", "Desktop": choice("global-desktop"), "Idle": choice("default"),
      "Unrelated": "keep",
    ]
    original["Displays"] = ["one": node("display-one"), "two": linkedDefault()]
    var spaces = try XCTUnwrap(original["Spaces"] as? [String: Any])
    spaces["space-b"] = ["Default": node("default-b"), "Displays": [String: Any]()]
    original["Spaces"] = spaces
    try write(original)
    var writes = 0
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 },
      persistJournal: { url, data in
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
        writes += 1
      })
    try await selection.synchronize(
      desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"], revision: "same")
    let journalBytes = try Data(contentsOf: journal)
    XCTAssertEqual(writes, 1)
    for check in 0..<20 {
      var external = try readStore()
      external["Unrelated"] = "external write \(check)"
      try write(external)
      try await selection.synchronize(
        desktopDisplays: ["one", "two"], screenSaverDisplays: ["one", "two"], revision: "same")
    }
    XCTAssertEqual(writes, 1, "An unchanged selection must not rewrite its journal")
    XCTAssertEqual(reloads, 1)
    XCTAssertEqual(try Data(contentsOf: journal), journalBytes)
    let current = try readStore()["Unrelated"]
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    original["Unrelated"] = current
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testSettledCheckStillReactsToEveryLaterStoreWrite() async throws {
    try write(fixture())
    var reloads = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { reloads += 1 })
    func check() async throws {
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"], revision: "same")
    }
    try await check()
    try await check()
    XCTAssertEqual(reloads, 1)
    // macOS replaces the store when a Space is created.
    var created = try readStore()
    var spaces = try XCTUnwrap(created["Spaces"] as? [String: Any])
    spaces["space-b"] = ["Default": node("default-b"), "Displays": [String: Any]()]
    created["Spaces"] = spaces
    try write(created)
    try await check()
    try await check()
    XCTAssertEqual(reloads, 2)
    let space = try XCTUnwrap((try readStore()["Spaces"] as? [String: [String: Any]])?["space-b"])
    XCTAssertEqual(
      provider(try XCTUnwrap((space["Displays"] as? [String: [String: Any]])?["one"]), key: "Desktop"),
      LockScreenConfiguration.extensionIdentifier)
    // System Settings may write in place, keeping the file's inode.
    var external = try readStore()
    var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
    displays["one"]?["Desktop"] = choice("user-selected")
    external["Displays"] = displays
    try PropertyListSerialization.data(fromPropertyList: external, format: .binary, options: 0)
      .write(to: store)
    await XCTAssertThrowsErrorAsync(try await check())
  }

  @MainActor
  func testInvalidLinkedOriginalPreservesStoreAndRecoveryJournal() async throws {
    try await assertInvalidBaselinePreservesRecovery(field: "linkedOriginal", linked: true)
  }

  @MainActor
  func testInvalidInheritedOriginalPreservesStoreAndRecoveryJournal() async throws {
    try await assertInvalidBaselinePreservesRecovery(field: "inheritedOriginal", linked: false)
  }

  @MainActor
  private func assertInvalidBaselinePreservesRecovery(field: String, linked: Bool) async throws {
    let invalidPayloads = [
      try PropertyListSerialization.data(fromPropertyList: ["not a dictionary"], format: .binary, options: 0),
      Data("not a property list".utf8),
    ]
    for payload in invalidPayloads {
      let displays: [String: Any] = linked ? ["one": linkedDefault()] : [:]
      let original: [String: Any] = [
        "SystemDefault": node("system"),
        "Displays": displays,
        "Spaces": [String: Any](),
      ]
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [])
      let validJournal = try Data(contentsOf: journal)
      let selectedStore = try Data(contentsOf: store)
      var saved = try XCTUnwrap(PropertyListSerialization.propertyList(
        from: validJournal, format: nil) as? [[String: Any]])
      let index = try XCTUnwrap(saved.firstIndex { $0["path"] as? [String] == ["Displays", "one"] })
      XCTAssertNotNil(saved[index][field])
      saved[index][field] = payload
      let invalidJournal = try PropertyListSerialization.data(fromPropertyList: saved, format: .binary, options: 0)
      try invalidJournal.write(to: journal, options: .atomic)
      var references = LockScreenWallpaperSelection.PictureReferences(journal: journal)
      XCTAssertThrowsError(try references.read())

      var reloads = 0
      let recovered = LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: { reloads += 1 })
      await XCTAssertThrowsErrorAsync(try await recovered.recover())
      XCTAssertEqual(try Data(contentsOf: store), selectedStore)
      XCTAssertEqual(try Data(contentsOf: journal), invalidJournal)
      XCTAssertEqual(reloads, 0)

      try validJournal.write(to: journal, options: .atomic)
      XCTAssertNoThrow(try references.read())
      try await recovered.recover()
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
      XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
      XCTAssertEqual(reloads, 1)
    }
  }

  @MainActor
  func testDecodedEmptyJournalIsRemovedAndMalformedJournalIsPreserved() async throws {
    try write(fixture())
    try PropertyListEncoder().encode([String]()).write(to: journal)
    var removes = 0
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: {},
      persistJournal: { url, data in
        if data == nil { removes += 1 }
        try LockScreenWallpaperSelection.persistJournalFile(url, data)
      })
    try await selection.recover()
    XCTAssertEqual(removes, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    let malformed = Data("not a property list".utf8)
    try malformed.write(to: journal)
    await XCTAssertThrowsErrorAsync(try await selection.recover())
    XCTAssertEqual(try Data(contentsOf: journal), malformed)
    XCTAssertEqual(removes, 1)
  }

  @MainActor
  func testSaverOnlyPreservesDesktopAndMetadataAcrossRevisionAndRecovery() async throws {
    var original = fixture()
    var displays = try XCTUnwrap(original["Displays"] as? [String: [String: Any]])
    displays["one"]?["Unknown"] = ["nested": "keep"]
    original["Displays"] = displays
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"], revision: "first")
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"], revision: "second")
    let selected = try readStore()
    let selectedDisplays = try XCTUnwrap(selected["Displays"] as? [String: [String: Any]])
    var actual = try XCTUnwrap(selectedDisplays["one"])
    XCTAssertEqual(provider(actual, key: "Idle"), LockScreenConfiguration.extensionIdentifier)
    actual["Idle"] = displays["one"]?["Idle"]
    XCTAssertEqual(actual as NSDictionary, displays["one"] as NSDictionary?)
    let spaces = try XCTUnwrap(selected["Spaces"] as? [String: [String: Any]])
    let spaceDisplays = try XCTUnwrap(spaces["space-a"]?["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(provider(try XCTUnwrap(spaceDisplays["one"]), key: "Desktop"), "space-one-desktop")
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testGlobalIdleOverrideYieldsToDisplaySaversAndRestoresOnDisableOrCrash() async throws {
    for type in ["idle", "individual"] {
      var original = fixture()
      var global: [String: Any] = [
        "Type": type, "Idle": choice("default"), "Unrelated": "keep",
      ]
      if type == "individual" { global["Desktop"] = choice("global-desktop") }
      original["AllSpacesAndDisplays"] = global
      try write(original)
      var reloads = 0
      let selection = LockScreenWallpaperSelection(
        storeURL: store, journalURL: journal, reload: { reloads += 1 })
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
      let selected = try readStore()
      let activeGlobal = selected["AllSpacesAndDisplays"] as? [String: Any]
      if type == "idle" {
        XCTAssertNil(activeGlobal, "A global Idle selection overrides every display")
      } else {
        XCTAssertEqual(activeGlobal?["Type"] as? String, "desktop")
        XCTAssertNil(activeGlobal?["Idle"])
        XCTAssertEqual(activeGlobal?["Desktop"] as? NSDictionary, global["Desktop"] as? NSDictionary)
      }
      let displays = try XCTUnwrap(selected["Displays"] as? [String: [String: Any]])
      XCTAssertEqual(provider(try XCTUnwrap(displays["one"]), key: "Idle"),
        LockScreenConfiguration.extensionIdentifier)
      XCTAssertEqual(displays["two"] as NSDictionary?,
        (original["Displays"] as? [String: Any])?["two"] as? NSDictionary)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
      XCTAssertEqual(reloads, 1)
      try await assertDiskRecovery(restores: original)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    }
  }

  @MainActor
  func testGlobalIdleRestoresWhenSaverDisablesWhileLockScreenRemainsEnabled() async throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": choice("default")]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [])
    XCTAssertEqual(try readStore()["AllSpacesAndDisplays"] as? NSDictionary,
      original["AllSpacesAndDisplays"] as? NSDictionary)
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    XCTAssertNil(try readStore()["AllSpacesAndDisplays"])
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [])
    let selected = try readStore()
    XCTAssertEqual(selected["AllSpacesAndDisplays"] as? NSDictionary,
      original["AllSpacesAndDisplays"] as? NSDictionary)
    let display = try XCTUnwrap((selected["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(provider(display, key: "Desktop"), LockScreenConfiguration.extensionIdentifier)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testNewGlobalSaverIsPreservedAndReportedInsteadOfSilentlyOverridden() async throws {
    for hadGlobalSaver in [false, true] {
      var original = fixture()
      if hadGlobalSaver {
        original["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": choice("default")]
      }
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
      var external = try readStore()
      let newGlobal: [String: Any] = ["Type": "idle", "Idle": choice("user-selected")]
      external["AllSpacesAndDisplays"] = newGlobal
      try write(external)
      await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"]))
      XCTAssertEqual(try readStore() as NSDictionary, external as NSDictionary)
      original["AllSpacesAndDisplays"] = newGlobal
      try await assertDiskRecovery(restores: original)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    }
  }

  @MainActor
  func testGlobalDesktopChangesSurviveRestoringTheScreenSaver() async throws {
    for type in ["idle", "individual"] {
      var original = fixture()
      var global: [String: Any] = ["Type": type, "Idle": choice("default")]
      if type == "individual" { global["Desktop"] = choice("old-desktop") }
      original["AllSpacesAndDisplays"] = global
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
      var external = try readStore()
      external["AllSpacesAndDisplays"] = [
        "Type": "desktop", "Desktop": choice("new-desktop"), "Unrelated": "new-metadata",
      ]
      try write(external)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
      global["Type"] = "individual"
      global["Desktop"] = choice("new-desktop")
      global["Unrelated"] = "new-metadata"
      original["AllSpacesAndDisplays"] = global
      try await assertDiskRecovery(restores: original)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
    }
  }

  @MainActor
  func testGlobalIdleSuppressionRemainsRecoverableWhenReloadFails() async throws {
    var original = fixture()
    original["AllSpacesAndDisplays"] = ["Type": "idle", "Idle": choice("default")]
    try write(original)
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal, reload: { throw CocoaError(.executableRuntimeMismatch) })
    await XCTAssertThrowsErrorAsync(try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"]))
    XCTAssertNil(try readStore()["AllSpacesAndDisplays"])
    try await assertDiskRecovery(restores: original)
  }

  @MainActor
  func testDesktopOnlyDoesNotClaimOrRepairIdle() async throws {
    var original = fixture()
    original["SystemDefault"] = [:] as [String: Any]
    original["AllSpacesAndDisplays"] = [:] as [String: Any]
    original["Spaces"] = [:] as [String: Any]
    var display = node("display-one")
    display["Idle"] = choice(LockScreenConfiguration.extensionIdentifier)
    original["Displays"] = ["one": display]
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [])
    let selected = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
    XCTAssertEqual(selected["Idle"] as? NSDictionary, display["Idle"] as? NSDictionary)
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testBothModesCanBeEnabledAndDisabledInEitherOrder() async throws {
    for firstSaver in [false, true] {
      for remainingSaver in [false, true] {
        let original = fixture()
        try write(original)
        let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
        try await selection.synchronize(
          desktopDisplays: firstSaver ? [] : ["one"],
          screenSaverDisplays: firstSaver ? ["one"] : [])
        try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
        try await assertDiskRecovery(restores: original)
        try await selection.synchronize(
          desktopDisplays: remainingSaver ? [] : ["one"],
          screenSaverDisplays: remainingSaver ? ["one"] : [])
        let selected = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
        XCTAssertEqual(
          provider(selected, key: "Desktop"),
          remainingSaver ? "display-one-desktop" : LockScreenConfiguration.extensionIdentifier)
        XCTAssertEqual(
          provider(selected, key: "Idle"),
          remainingSaver ? LockScreenConfiguration.extensionIdentifier : "display-one-idle")
        try await assertDiskRecovery(restores: original)
        try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
        XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
      }
    }
  }

  @MainActor
  func testUnmanagedExternalFieldCanChangeAndItsLatestChoiceIsJournaledOnActivation() async throws {
    for saver in [false, true] {
      try write(fixture())
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(
        desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : [])
      let externalKey = saver ? "Desktop" : "Idle"
      var external = try readStore()
      var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
      displays["one"]?[externalKey] = choice("latest-user-choice")
      displays["one"]?["Unrelated"] = "latest-user-metadata"
      external["Displays"] = displays
      try write(external)
      try await selection.synchronize(
        desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : [],
        revision: "refresh")
      let refreshed = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(refreshed, key: externalKey), "latest-user-choice")
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      let restored = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(restored, key: externalKey), "latest-user-choice")
      XCTAssertEqual(provider(restored, key: saver ? "Idle" : "Desktop"),
        saver ? "display-one-idle" : "display-one-desktop")
      XCTAssertEqual(restored["Unrelated"] as? String, "latest-user-metadata")
    }
  }

  @MainActor
  func testExternalOwnedFieldCanBeReleasedWhileOtherModeContinues() async throws {
    for saver in [false, true] {
      try write(fixture())
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
      let externalKey = saver ? "Desktop" : "Idle"
      var external = try readStore()
      var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
      displays["one"]?[externalKey] = choice("foreign-choice")
      external["Displays"] = displays
      try write(external)
      await XCTAssertThrowsErrorAsync(
        try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
      try await selection.synchronize(
        desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : [],
        revision: "other-mode-keeps-running")
      let selected = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(selected, key: externalKey), "foreign-choice")
      XCTAssertEqual(provider(selected, key: saver ? "Idle" : "Desktop"),
        LockScreenConfiguration.extensionIdentifier)
      try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
      let restored = try XCTUnwrap((try readStore()["Displays"] as? [String: [String: Any]])?["one"])
      XCTAssertEqual(provider(restored, key: externalKey), "foreign-choice")
      XCTAssertEqual(provider(restored, key: saver ? "Idle" : "Desktop"),
        saver ? "display-one-idle" : "display-one-desktop")
    }
  }

  @MainActor
  func testNewSpaceFallbackCopiesRestoreOneModeAtATime() async throws {
    for remainingSaver in [false, true] {
      let original = fixture()
      try write(original)
      let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
      var copied = try readStore()
      let owned = try XCTUnwrap((copied["Displays"] as? [String: [String: Any]])?["one"])
      var system = try XCTUnwrap(copied["SystemDefault"] as? [String: Any])
      system["Desktop"] = owned["Desktop"]
      system["Idle"] = owned["Idle"]
      copied["SystemDefault"] = system
      var spaces = try XCTUnwrap(copied["Spaces"] as? [String: Any])
      var inherited = node("new-space")
      inherited["Desktop"] = owned["Desktop"]
      inherited["Idle"] = owned["Idle"]
      spaces["new"] = ["Default": inherited, "Displays": ["one": inherited]]
      copied["Spaces"] = spaces
      try write(copied)
      try await selection.synchronize(
        desktopDisplays: remainingSaver ? [] : ["one"],
        screenSaverDisplays: remainingSaver ? ["one"] : [])
      let newSpace = try XCTUnwrap((try readStore()["Spaces"] as? [String: [String: Any]])?["new"])
      let newDisplay = try XCTUnwrap((newSpace["Displays"] as? [String: [String: Any]])?["one"])
      let newDefault = try XCTUnwrap(newSpace["Default"] as? [String: Any])
      let removedKey = remainingSaver ? "Desktop" : "Idle"
      XCTAssertEqual(provider(newDisplay, key: removedKey),
        remainingSaver ? "display-one-desktop" : "display-one-idle")
      XCTAssertEqual(provider(newDefault, key: removedKey),
        remainingSaver ? "system-desktop" : "system-idle")
      XCTAssertEqual(provider(newDisplay, key: remainingSaver ? "Idle" : "Desktop"),
        LockScreenConfiguration.extensionIdentifier)
      let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
      try await recovered.recover()
      let restoredSpace = try XCTUnwrap((try readStore()["Spaces"] as? [String: [String: Any]])?["new"])
      let restoredDisplay = try XCTUnwrap((restoredSpace["Displays"] as? [String: [String: Any]])?["one"])
      let restoredDefault = try XCTUnwrap(restoredSpace["Default"] as? [String: Any])
      XCTAssertEqual(provider(restoredDisplay, key: "Desktop"), "display-one-desktop")
      XCTAssertEqual(provider(restoredDisplay, key: "Idle"), "display-one-idle")
      XCTAssertEqual(provider(restoredDefault, key: "Desktop"), "system-desktop")
      XCTAssertEqual(provider(restoredDefault, key: "Idle"), "system-idle")
      XCTAssertEqual(restoredDisplay["Unrelated"] as? String, "new-space")
    }
  }

  @MainActor
  func testLegacyBothFieldJournalRecoversWithoutClaimingExternalChanges() async throws {
    let original = fixture()
    try write(original)
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    var legacy = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: Data(contentsOf: journal), format: nil)
        as? [[String: Any]])
    legacy.removeAll { $0["path"] as? [String] == ["AllSpacesAndDisplays"] }
    for index in legacy.indices {
      legacy[index].removeValue(forKey: "fields")
      legacy[index].removeValue(forKey: "typeOwned")
      let path = try XCTUnwrap(legacy[index]["path"] as? [String])
      var saved = original
      for key in path { saved = try XCTUnwrap(saved[key] as? [String: Any]) }
      legacy[index]["original"] = try PropertyListSerialization.data(
        fromPropertyList: saved.filter { ["Desktop", "Idle", "Type"].contains($0.key) },
        format: .binary, options: 0)
    }
    try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
      .write(to: journal, options: .atomic)
    var expected = original
    var external = try readStore()
    var displays = try XCTUnwrap(external["Displays"] as? [String: [String: Any]])
    displays["one"]?["Desktop"] = choice("foreign-choice")
    external["Displays"] = displays
    try write(external)
    var expectedDisplays = try XCTUnwrap(expected["Displays"] as? [String: [String: Any]])
    expectedDisplays["one"]?["Desktop"] = choice("foreign-choice")
    expected["Displays"] = expectedDisplays
    let recovered = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
    try await recovered.recover()
    XCTAssertEqual(try readStore() as NSDictionary, expected as NSDictionary)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
  }

  @MainActor
  func testSameDisplayFieldExpansionReloadFailureRetainsBothRestorationChoices() async throws {
    let original = fixture()
    try write(original)
    var failReload = false
    let selection = LockScreenWallpaperSelection(
      storeURL: store, journalURL: journal,
      reload: { if failReload { throw CocoaError(.executableRuntimeMismatch) } })
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
    failReload = true
    await XCTAssertThrowsErrorAsync(
      try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"]))
    try await assertDiskRecovery(restores: original)
    failReload = false
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: ["one"])
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: ["one"])
    try await assertDiskRecovery(restores: original)
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
  }

  @MainActor
  func testNonIndividualDisplayConfigurationIsRejectedWithoutChangingEitherChoice() async throws {
    for type in ["linked", "idle", "unknown"] {
      for saver in [false, true] {
        var original = fixture()
        var displays = try XCTUnwrap(original["Displays"] as? [String: [String: Any]])
        displays["one"]?["Type"] = type
        displays["one"]?["Linked"] = choice("effective-linked-choice")
        original["Displays"] = displays
        try write(original)
        let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: {})
        await XCTAssertThrowsErrorAsync(try await selection.synchronize(
          desktopDisplays: saver ? [] : ["one"], screenSaverDisplays: saver ? ["one"] : []))
        XCTAssertEqual(try readStore() as NSDictionary, original as NSDictionary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
      }
    }
  }

  // MARK: The scene the extension is handed

  private func publishedScene(
    framing: LockScreenFraming? = nil, scalingMode: Int32 = 3
  ) -> LockScreenScene {
    LockScreenScene(
      displayID: 1, title: "t", projectPath: "revisions/a/project.json",
      assetsPath: "revisions/a", previewPath: nil, fps: 30, scalingMode: scalingMode,
      scalingFactor: 1, propertiesJSON: nil, paused: false, framing: framing)
  }

  /// A configuration an app that predates the position wrote has no `framing` key.
  /// The extension has to read it as centred, not refuse the file.
  func testAConfigurationWrittenBeforePositionsExistedReadsAsCentred() throws {
    let json = """
      {"version":2,"revision":"r","lockScreenEnabled":true,"screenSaverEnabled":false,\
      "scenes":[{"displayID":1,"title":"t","projectPath":"revisions/a/project.json",\
      "assetsPath":"revisions/a","fps":30,"scalingMode":3,"scalingFactor":1,"paused":false}]}
      """
    let scene = try XCTUnwrap(
      try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(json.utf8)).scenes.first)
    XCTAssertNil(scene.framing)
    XCTAssertEqual(scene.effectiveFraming, .centered)
    XCTAssertTrue(scene.effectiveFraming.isValid)
  }

  func testAPositionTravelsInTheFileAndAnUnmovedSceneKeepsTheOldShape() throws {
    let encoder = JSONEncoder()
    let moved = publishedScene(framing: LockScreenFraming(panX: 0.2, panY: 0.8))
    let decoded = try JSONDecoder().decode(LockScreenScene.self, from: encoder.encode(moved))
    XCTAssertEqual(decoded.framing, LockScreenFraming(panX: 0.2, panY: 0.8))
    XCTAssertEqual(decoded, moved)

    // Nothing is written for a scene without a position, so a web page's entry and the
    // file an older extension copy reads stay exactly what they were before.
    let plain = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: encoder.encode(publishedScene())) as? [String: Any])
    XCTAssertNil(plain["framing"])
  }

  func testAMovedPictureReplacesTheRendererButPlaybackSettingsDoNot() {
    let base = publishedScene(framing: LockScreenFraming(panX: 0.2, panY: 0.8))
    var other = base
    other.framing = LockScreenFraming(panX: 0.2, panY: 0.9)
    XCTAssertFalse(base.sharesRenderer(with: other), "the other axis moved")
    other.framing = LockScreenFraming(panX: 0.7, panY: 0.8)
    XCTAssertFalse(base.sharesRenderer(with: other), "one axis moved")
    other.framing = nil
    XCTAssertFalse(base.sharesRenderer(with: other), "back to the middle")
    XCTAssertFalse(publishedScene().sharesRenderer(with: base), "out of the middle")

    // Only the frame rate, the title, the pause and the preview apply to a running renderer.
    other = base
    other.fps = 60
    other.title = "renamed"
    other.paused = true
    other.previewPath = "revisions/a/preview.png"
    XCTAssertTrue(base.sharesRenderer(with: other))
    XCTAssertTrue(other.sharesRenderer(with: base))

    // The renderer reads these when it is built, so a change of any one replaces it.
    let changes: [(String, (inout LockScreenScene) -> Void)] = [
      ("project", { $0.projectPath = "revisions/b/project.json" }),
      ("assets", { $0.assetsPath = "revisions/b" }),
      ("web entry", { $0.webEntryFile = "index.html" }),
      ("properties", { $0.propertiesJSON = #"{"speed":2}"# }),
      ("scaling mode", { $0.scalingMode = 2 }),
      ("scaling factor", { $0.scalingFactor = 1.5 }),
      ("position", { $0.framing = LockScreenFraming(panX: 0, panY: 1) }),
    ]
    for (name, change) in changes {
      var changed = base
      change(&changed)
      XCTAssertFalse(base.sharesRenderer(with: changed), name)
    }
  }

  /// A file without the key and a file that names the middle describe the same
  /// picture, so republishing one for the other must not rebuild the renderer.
  func testNoPositionAndTheMiddleAreTheSamePicture() {
    let unset = publishedScene()
    let middle = publishedScene(framing: LockScreenFraming(panX: 0.5, panY: 0.5))
    XCTAssertTrue(unset.sharesRenderer(with: middle))
    XCTAssertTrue(middle.sharesRenderer(with: unset))
    XCTAssertEqual(unset.effectiveFraming, middle.effectiveFraming)
  }

  func testAPositionOutsideTheRoomIsInvalidInsteadOfDrawnSomewhereElse() {
    for (panX, panY) in [(0.0, 0.0), (1.0, 1.0), (0.5, 0.0), (0.0, 1.0)] {
      XCTAssertTrue(LockScreenFraming(panX: panX, panY: panY).isValid, "\(panX), \(panY)")
    }
    for (panX, panY) in [
      (-0.001, 0.5), (0.5, 1.001), (2, 0.5), (0.5, -1), (.nan, 0.5), (0.5, .nan),
      (.infinity, 0.5), (0.5, -.infinity),
    ] {
      XCTAssertFalse(LockScreenFraming(panX: panX, panY: panY).isValid, "\(panX), \(panY)")
    }
  }

  // MARK: The scene renderer is no longer a choice

  /// A configuration an older app wrote may carry a `sceneRenderer` key naming any of the three old
  /// renderers, or a name nobody knows. The extension reads past it: there is one renderer, so the key
  /// decides nothing and the file is not refused.
  func testAnOldSceneRendererKeyIsReadPastWhateverItNames() throws {
    for name in ["compatibility", "native_metal_preferred", "native_metal_only", "somethingNew"] {
      let json = """
        {"version":2,"revision":"r","lockScreenEnabled":true,"screenSaverEnabled":false,\
        "scenes":[{"displayID":1,"title":"t","projectPath":"revisions/a/project.json",\
        "assetsPath":"revisions/a","fps":30,"scalingMode":3,"scalingFactor":1,"paused":false,\
        "sceneRenderer":"\(name)"}]}
        """
      let configuration = try JSONDecoder().decode(LockScreenConfiguration.self, from: Data(json.utf8))
      XCTAssertEqual(configuration.version, LockScreenConfiguration.supportedVersion, name)
      XCTAssertEqual(configuration.scenes.first, publishedScene(), name)
    }
  }

  func testTheSceneWrittenNowCarriesNoRendererKey() throws {
    let plain = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(publishedScene())) as? [String: Any])
    XCTAssertNil(plain["sceneRenderer"], "there is no renderer to name")
  }

  // MARK: The native video player the extension may use

  func testTheNativeVideoFileTravelsInTheFileAndAnOlderFileKeepsTheOldShape() throws {
    let encoder = JSONEncoder()
    var scene = publishedScene()
    scene.plainVideo = true
    scene.nativeVideoFile = "clip.mp4"
    let decoded = try JSONDecoder().decode(LockScreenScene.self, from: encoder.encode(scene))
    XCTAssertEqual(decoded.nativeVideoFile, "clip.mp4")
    XCTAssertEqual(decoded.plainVideo, true)
    XCTAssertEqual(decoded, scene)
    let plain = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: encoder.encode(publishedScene())) as? [String: Any])
    XCTAssertNil(plain["nativeVideoFile"], "without the choice no key is written")
    XCTAssertNil(plain["plainVideo"], "a scene writes no video key")
    let json = Data(#"{"displayID":1,"title":"t","projectPath":"p","assetsPath":"a","fps":30,"scalingMode":3,"scalingFactor":1,"paused":false}"#.utf8)
    let older = try JSONDecoder().decode(LockScreenScene.self, from: json)
    XCTAssertNil(older.nativeVideoFile)
    XCTAssertNil(older.plainVideo)
  }

  func testBeingAVideoOrNotAndTheFileItPlaysReplaceTheRenderer() {
    let scene = publishedScene()
    var native = scene
    native.plainVideo = true
    native.nativeVideoFile = "clip.mp4"
    XCTAssertFalse(scene.sharesRenderer(with: native))
    XCTAssertFalse(native.sharesRenderer(with: scene))
    var missing = native
    missing.nativeVideoFile = nil
    XCTAssertFalse(native.sharesRenderer(with: missing), "a clip that appeared is played, not held")
    var other = native
    other.nativeVideoFile = "other.mp4"
    XCTAssertFalse(native.sharesRenderer(with: other))
  }

  /// A clip plays at its own rate, so no frame rate decides whether the native player may play
  /// it: a new rate keeps the running player, and the scene engine takes the new rate while it
  /// runs.
  func testANewFrameRateKeepsTheNativePlayerAndTheSceneEngine() {
    var native = publishedScene()
    native.nativeVideoFile = "clip.mp4"
    var faster = native
    faster.fps = 60
    XCTAssertTrue(native.sharesRenderer(with: faster))
    let engine = publishedScene()
    var engineFaster = engine
    engineFaster.fps = 60
    XCTAssertTrue(engine.sharesRenderer(with: engineFaster))
    // Pause and title still apply to a running player.
    var paused = native
    paused.paused = true
    paused.title = "renamed"
    XCTAssertTrue(native.sharesRenderer(with: paused))
  }

  func testRenderScaleAndLanguageDecodeBackwardCompatiblyClampAndUpdateInPlace() throws {
    let legacyJSON = Data(#"{"displayID":1,"title":"t","projectPath":"p","assetsPath":"a","fps":30,"scalingMode":3,"scalingFactor":1,"paused":false}"#.utf8)
    let legacy = try JSONDecoder().decode(LockScreenScene.self, from: legacyJSON)
    XCTAssertNil(legacy.renderScale)
    XCTAssertNil(legacy.language)
    XCTAssertEqual(legacy.effectiveRenderScale, 1.0)

    for (raw, expected) in [
      (0.0, 0.25), (-1.0, 0.25), (0.25, 0.25), (0.5, 0.5), (0.75, 0.75), (1.0, 1.0),
      (2.5, 1.0), (.nan, 1.0), (.infinity, 1.0), (-.infinity, 1.0),
    ] {
      var scene = legacy
      scene.renderScale = raw
      XCTAssertEqual(scene.effectiveRenderScale, expected, "raw=\(raw)")
    }

    var scaled = legacy
    scaled.renderScale = 0.75
    scaled.language = "zh-Hans"
    let roundTripped = try JSONDecoder().decode(LockScreenScene.self, from: JSONEncoder().encode(scaled))
    XCTAssertEqual(roundTripped.renderScale, 0.75)
    XCTAssertEqual(roundTripped.effectiveRenderScale, 0.75)
    XCTAssertEqual(roundTripped.language, "zh-Hans")
    XCTAssertEqual(roundTripped.effectiveLanguage, "zh-cn")
    XCTAssertTrue(
      legacy.sharesRenderer(with: scaled),
      "renderScale and language update live on the running surface without replacing the renderer")
  }

  @MainActor
  func testRecoveringSynchronizeCleansOrphanedSpaceEntriesWhileKeepingManualSelections() async throws {
    var original = fixture()
    original["Displays"] = [
      "one": node("display-one"),
      "manual": [
        "Type": "individual",
        "Desktop": choice(LockScreenConfiguration.extensionIdentifier),
        "Idle": choice("manual-idle"),
      ],
    ]
    try write(original)
    var reloads = 0
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: { reloads += 1 })
    try await selection.synchronize(desktopDisplays: ["one"], screenSaverDisplays: [], revision: "live-rev")
    XCTAssertEqual(reloads, 1)

    // Simulate a vanished transient display leaving orphaned revisioned entries in multiple Spaces.
    var mutated = try readStore()
    var spaces = try XCTUnwrap(mutated["Spaces"] as? [String: Any])
    let orphan: [String: Any] = [
      "Content": [
        "Choices": [[
          "Provider": LockScreenConfiguration.extensionIdentifier,
          "Configuration": Data("current:transient-rev".utf8),
          "Files": [String](),
        ]],
        "Shuffle": "$null",
      ],
      "LastSet": Date(timeIntervalSince1970: 2),
    ]
    for spaceID in ["space-a", "space-b"] {
      var space = (spaces[spaceID] as? [String: Any]) ?? [
        "Default": node("default-\(spaceID)"),
        "Displays": [String: Any](),
      ]
      var spaceDisplays = (space["Displays"] as? [String: Any]) ?? [:]
      spaceDisplays["vanished"] = [
        "Type": "individual",
        "Desktop": orphan,
        "Idle": choice("vanished-idle"),
      ]
      space["Displays"] = spaceDisplays
      spaces[spaceID] = space
    }
    mutated["Spaces"] = spaces
    try write(mutated)

    // Non-recovering synchronize restores journaled display "one" only, leaving vanished orphans behind;
    // recovering synchronize must clean up both journaled entries and revisioned orphans in one pass.
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [], recovering: true)
    XCTAssertEqual(reloads, 2)

    let restored = try readStore()
    let restoredDisplays = try XCTUnwrap(restored["Displays"] as? [String: [String: Any]])
    XCTAssertEqual(provider(try XCTUnwrap(restoredDisplays["one"]), key: "Desktop"), "display-one-desktop")
    XCTAssertEqual(
      provider(try XCTUnwrap(restoredDisplays["manual"]), key: "Desktop"),
      LockScreenConfiguration.extensionIdentifier,
      "A manual plain-current selection must not be overwritten by orphan recovery")
    let restoredSpaces = try XCTUnwrap(restored["Spaces"] as? [String: [String: Any]])
    let spaceAVanished = try XCTUnwrap(
      (restoredSpaces["space-a"]?["Displays"] as? [String: [String: Any]])?["vanished"])
    XCTAssertEqual(provider(spaceAVanished, key: "Desktop"), "default-a-desktop")
    XCTAssertEqual(provider(spaceAVanished, key: "Idle"), "vanished-idle")
    let spaceBVanished = try XCTUnwrap(
      (restoredSpaces["space-b"]?["Displays"] as? [String: [String: Any]])?["vanished"])
    XCTAssertEqual(provider(spaceBVanished, key: "Desktop"), "default-space-b-desktop")
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))

    // A second recovering synchronize on the clean store is a no-op with no reload.
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [], recovering: true)
    XCTAssertEqual(reloads, 2)
  }

  @MainActor
  func testRecoveringSynchronizeScansEmptyJournalAfterNonRecoveringSyncAndHandlesMissingStore() async throws {
    let missing = root.appendingPathComponent("absent/Index.plist")
    let missingSelection = LockScreenWallpaperSelection(
      storeURL: missing, journalURL: journal, reload: { XCTFail("Missing store must not reload") })
    try await missingSelection.synchronize(desktopDisplays: [], screenSaverDisplays: [], recovering: true)

    var original = fixture()
    let orphan: [String: Any] = [
      "Content": [
        "Choices": [[
          "Provider": LockScreenConfiguration.extensionIdentifier,
          "Configuration": Data("current:leftover-rev".utf8),
          "Files": [String](),
        ]],
        "Shuffle": "$null",
      ],
      "LastSet": Date(timeIntervalSince1970: 2),
    ]
    var spaces = try XCTUnwrap(original["Spaces"] as? [String: Any])
    var spaceA = try XCTUnwrap(spaces["space-a"] as? [String: Any])
    var spaceDisplays = try XCTUnwrap(spaceA["Displays"] as? [String: Any])
    spaceDisplays["vanished"] = [
      "Type": "individual",
      "Desktop": orphan,
      "Idle": choice("vanished-idle"),
    ]
    spaceA["Displays"] = spaceDisplays
    spaces["space-a"] = spaceA
    original["Spaces"] = spaces
    try write(original)

    var reloads = 0
    let selection = LockScreenWallpaperSelection(storeURL: store, journalURL: journal, reload: { reloads += 1 })
    // A non-recovering empty synchronize does not scan orphans; a recovering one on the exact same
    // store version must still scan and clean up the orphan.
    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [])
    XCTAssertEqual(reloads, 0)

    try await selection.synchronize(desktopDisplays: [], screenSaverDisplays: [], recovering: true)
    XCTAssertEqual(reloads, 1)
    let restored = try readStore()
    let restoredSpaces = try XCTUnwrap(restored["Spaces"] as? [String: [String: Any]])
    let vanished = try XCTUnwrap(
      (restoredSpaces["space-a"]?["Displays"] as? [String: [String: Any]])?["vanished"])
    XCTAssertEqual(provider(vanished, key: "Desktop"), "default-a-desktop")
  }
}
