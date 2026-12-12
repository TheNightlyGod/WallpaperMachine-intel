import XCTest
@testable import WallpaperMachine

@MainActor
final class PlaylistStoreTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        defaults = try TemporaryDefaults.make(for: self).defaults
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }


    /// One saved plan is not in a shape this build reads. The other still loads, and saving,
    /// renaming or deleting plans leaves the unreadable one in the saved list.
    func testAnUnreadablePlanSurvivesChangesToTheOthers() throws {
        let playlist = String(decoding: try JSONEncoder().encode(DisplayPlaylist()), as: UTF8.self)
        defaults.set(
            Data(#"[{"id":"a","name":"Work","playlist":\#(playlist)},{"id":"b","name":7,"later":true}]"#.utf8),
            forKey: PlaylistStore.plansKey)

        let store = PlaylistStore(defaults: defaults)
        XCTAssertEqual(store.plans.map(\.id), ["a"])
        try store.renamePlan("a", name: "Office")
        let added = try store.savePlan(from: "primary", name: "Home")
        try store.deletePlan(added.id)

        let saved = try XCTUnwrap(defaults.data(forKey: PlaylistStore.plansKey))
        let plans = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [[String: Any]])
        XCTAssertEqual(plans.map { $0["id"] as? String }, ["a", "b"])
        XCTAssertEqual(plans.first?["name"] as? String, "Office")
        XCTAssertEqual(plans.last?["later"] as? Bool, true)
    }

    func testPlaylistsAndDatesOutliveTheApp() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") {
            $0.mode = .rotate
            $0.order = .shuffle
            $0.interval = 60
        }
        store.add(["a", "b", "a"], to: "primary")
        let due = Date(timeIntervalSince1970: 1_800_000_000)
        store.schedule("primary", at: due)

        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.playlist(for: "primary").mode, .rotate)
        XCTAssertEqual(reloaded.playlist(for: "primary").order, .shuffle)
        XCTAssertEqual(reloaded.playlist(for: "primary").interval, 60)
        XCTAssertEqual(reloaded.playlist(for: "primary").wallpaperIDs, ["a", "b"], "a wallpaper is on a list once")
        XCTAssertEqual(reloaded.nextChange["primary"], due)
    }

    func testCustomIntervalsOutliveTheAppAndOutOfRangeOnesFallBack() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.interval = 45 }
        XCTAssertEqual(PlaylistStore(defaults: defaults).playlist(for: "primary").interval, 45)

        for stored in [0, 7 * 24 * 60 + 1] {
            let data = try XCTUnwrap(#"{"mode":"rotate","interval":\#(stored)}"#.data(using: .utf8))
            let playlist = try JSONDecoder().decode(DisplayPlaylist.self, from: data)
            XCTAssertEqual(playlist.interval, DisplayPlaylist().interval, "\(stored) minutes is outside the range")
        }
    }

    func testChangingTheRhythmStartsAFreshWait() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate }
        store.schedule("primary", at: Date())
        store.add(["a"], to: "primary")
        XCTAssertNotNil(store.nextChange["primary"], "editing the list keeps the wait")
        store.update("primary") { $0.interval = 120 }
        XCTAssertNil(store.nextChange["primary"])
    }

    /// A playlist saved before the trigger existed rotates on its interval, and moving it to the
    /// unlock trigger (or back) forgets the date it had.
    func testTriggerDefaultsToIntervalForOlderRecordsAndChangingItStartsFresh() throws {
        let older = try XCTUnwrap(#"{"mode":"rotate","interval":15}"#.data(using: .utf8))
        let playlist = try JSONDecoder().decode(DisplayPlaylist.self, from: older)
        XCTAssertEqual(playlist.trigger, .interval)
        XCTAssertTrue(playlist.hasTimer)
        let unknown = try XCTUnwrap(#"{"mode":"rotate","trigger":"weekly"}"#.data(using: .utf8))
        XCTAssertEqual(try JSONDecoder().decode(DisplayPlaylist.self, from: unknown).trigger, .interval,
                       "a trigger this build does not know rotates on the interval")

        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate }
        store.schedule("primary", at: Date())
        store.update("primary") { $0.trigger = .unlock }
        XCTAssertNil(store.nextChange["primary"], "an unlock rotation has no date")
        XCTAssertFalse(store.playlist(for: "primary").hasTimer)
        XCTAssertEqual(PlaylistStore(defaults: defaults).playlist(for: "primary").trigger, .unlock)
        XCTAssertEqual(PlaylistStore(defaults: defaults).playlist(for: "primary").interval, 30, "the interval is kept for later")

        store.schedule("primary", at: Date())
        store.update("primary") { $0.trigger = .interval }
        XCTAssertNil(store.nextChange["primary"], "going back to a timer starts a fresh wait too")
    }

    /// Applying a saved playlist or restoring one after a Focus dates a change only when the
    /// playlist has a timer.
    func testOnlyAPlaylistWithATimerIsDatedWhenAPlanIsAppliedOrRestored() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("source") { $0.mode = .rotate; $0.trigger = .unlock }
        let unlockPlan = try store.savePlan(from: "source", name: "On unlock")
        store.update("source") { $0.trigger = .interval }
        let timedPlan = try store.savePlan(from: "source", name: "Timed")

        try store.applyPlan(unlockPlan.id, to: "primary")
        XCTAssertEqual(store.playlist(for: "primary").trigger, .unlock)
        XCTAssertNil(store.nextChange["primary"])
        try store.applyPlan(timedPlan.id, to: "primary")
        XCTAssertEqual(store.nextChange["primary"], .distantPast)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        store.restore(unlockPlan.playlist, on: "second", now: now)
        XCTAssertNil(store.nextChange["second"])
        store.restore(timedPlan.playlist, on: "second", now: now)
        XCTAssertEqual(store.nextChange["second"], now.addingTimeInterval(30 * 60))
    }

    func testReorderingPreservesMembershipAndDeadlineAndDetachesSavedPlan() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.source = .list; $0.wallpaperIDs = ["a", "b", "c"] }
        let plan = try store.savePlan(from: "primary", name: "Original")
        try store.applyPlan(plan.id, to: "primary")
        let deadline = Date(timeIntervalSince1970: 1_800_000_000)
        store.schedule("primary", at: deadline)
        try store.reorder(["c", "a", "b"], on: "primary", expected: ["a", "b", "c"])
        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.playlist(for: "primary").wallpaperIDs, ["c", "a", "b"])
        XCTAssertNil(reloaded.playlist(for: "primary").planID)
        XCTAssertEqual(reloaded.nextChange["primary"], deadline)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.playlist.wallpaperIDs, ["a", "b", "c"])
    }

    func testStaleDuplicateOrForeignReordersLeaveTheListIntact() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.source = .list; $0.wallpaperIDs = ["a", "b", "c"] }
        for ids in [["a", "b"], ["a", "a", "c"], ["a", "b", "elsewhere"]] {
            XCTAssertThrowsError(try store.reorder(ids, on: "primary"))
        }
        XCTAssertThrowsError(try store.reorder(["c", "b", "a"], on: "primary", expected: ["b", "a", "c"]))
        XCTAssertEqual(store.playlist(for: "primary").wallpaperIDs, ["a", "b", "c"])
        store.update("primary") { $0.source = .collection }
        XCTAssertThrowsError(try store.reorder(["c", "b", "a"], on: "primary"))
    }

    func testWallpapersThatLeaveTheLibraryLeaveEveryPlaylist() {
        let store = PlaylistStore(defaults: defaults)
        store.add(["a", "b"], to: "primary")
        store.update("second") {
            $0.mode = .dayNight
            $0.dayWallpaperID = "b"
            $0.nightWallpaperID = "c"
        }
        store.forget(["b"])
        XCTAssertEqual(store.playlist(for: "primary").wallpaperIDs, ["a"])
        XCTAssertNil(store.playlist(for: "second").dayWallpaperID)
        XCTAssertEqual(store.playlist(for: "second").nightWallpaperID, "c")
        XCTAssertNil(PlaylistStore(defaults: defaults).playlist(for: "second").dayWallpaperID)
    }

    func testRedatingToTheSameDateIsNotAChange() {
        let store = PlaylistStore(defaults: defaults)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        store.schedule("primary", at: date)
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(
            forName: PlaylistStore.didChangeNotification, object: store, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        store.schedule("primary", at: date)
        XCTAssertEqual(posts.value, 0, "the scheduler re-dates on every evaluation without a feedback loop")
    }
    func testPlansCopyAcrossDisplaysAndManualEditsDetachOnlyThatDisplay() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") {
            $0.mode = .rotate
            $0.source = .list
            $0.wallpaperIDs = ["a", "b"]
            $0.interval = 60
        }
        let plan = try store.savePlan(from: "primary", name: " Evening ")
        try store.applyPlan(plan.id, to: "primary")
        try store.applyPlan(plan.id, to: "second")
        store.update("second") { $0.interval = 60 }
        XCTAssertEqual(store.playlist(for: "second").planID, plan.id, "a no-op keeps the active plan")
        store.update("second") { $0.interval = 120 }
        XCTAssertNil(store.playlist(for: "second").planID)
        XCTAssertEqual(store.playlist(for: "primary").interval, 60)
        XCTAssertEqual(store.plan(id: plan.id)?.playlist.interval, 60)
        XCTAssertNil(store.plan(id: plan.id)?.playlist.planID)
        try store.renamePlan(plan.id, name: "Night")
        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.name, "Night")
        XCTAssertEqual(reloaded.playlist(for: "primary").planID, plan.id)
        XCTAssertEqual(reloaded.playlist(for: "second").interval, 120)
        XCTAssertEqual(reloaded.nextChange["primary"], .distantPast)
    }

    func testPlanDeletionRetainsActiveCopyAndItsSchedule() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.source = .list; $0.wallpaperIDs = ["a", "b"] }
        let plan = try store.savePlan(from: "primary", name: "Rotation")
        try store.applyPlan(plan.id, to: "second")
        let due = Date(timeIntervalSince1970: 1_800_000_000)
        store.schedule("second", at: due)
        try store.deletePlan(plan.id)
        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertNil(reloaded.plan(id: plan.id))
        XCTAssertEqual(reloaded.playlist(for: "second").wallpaperIDs, ["a", "b"])
        XCTAssertNil(reloaded.playlist(for: "second").planID)
        XCTAssertEqual(reloaded.nextChange["second"], due)
        XCTAssertThrowsError(try store.applyPlan(plan.id, to: "primary"))
    }

    func testDeletingWallpapersCleansInactivePlansAsWellAsActiveDisplays() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") {
            $0.wallpaperIDs = ["a", "b"]
            $0.dayWallpaperID = "b"
            $0.nightWallpaperID = "c"
        }
        let plan = try store.savePlan(from: "primary", name: "Day")
        store.forget(["b"])
        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.playlist.wallpaperIDs, ["a"])
        XCTAssertNil(reloaded.plan(id: plan.id)?.playlist.dayWallpaperID)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.playlist.nightWallpaperID, "c")
    }

    func testRemovingCollectionEmptiesReferencesWithoutExpandingRotation() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") {
            $0.mode = .rotate; $0.source = .collection; $0.collectionID = "collection"
            $0.wallpaperIDs = ["stale-list"]
        }
        let plan = try store.savePlan(from: "primary", name: "Collection")
        try store.applyPlan(plan.id, to: "second")
        store.forgetCollection("collection")
        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.playlist(for: "second").source, .list)
        XCTAssertEqual(reloaded.playlist(for: "second").wallpaperIDs, [])
        XCTAssertNil(reloaded.playlist(for: "second").collectionID)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.playlist.source, .list)
        XCTAssertEqual(reloaded.plan(id: plan.id)?.playlist.wallpaperIDs, [])
    }

    /// A display the user emptied stays empty across a relaunch, and anything that turns the
    /// playlist off or chooses another one is the end of the wait.
    func testAHoldOutlivesTheAppAndEndsWithTheMode() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.source = .list; $0.wallpaperIDs = ["a", "b"] }
        store.schedule("primary", at: Date(timeIntervalSince1970: 1_800_000_000))
        store.setHold(.removedWallpaper, on: "primary")
        XCTAssertEqual(store.holds, ["primary": .removedWallpaper])
        XCTAssertNil(store.nextChange["primary"], "a waiting display has no deadline")

        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.holds, ["primary": .removedWallpaper])
        XCTAssertNil(reloaded.nextChange["primary"])

        reloaded.update("primary") { $0.interval = 60 }
        XCTAssertEqual(reloaded.holds["primary"], .removedWallpaper, "another rhythm is not a request to fill the display")
        reloaded.update("primary") { $0.mode = .off }
        XCTAssertTrue(reloaded.holds.isEmpty, "an Off playlist has nothing to wait for")
        XCTAssertTrue(PlaylistStore(defaults: defaults).holds.isEmpty)

        reloaded.update("primary") { $0.mode = .rotate }
        let plan = try reloaded.savePlan(from: "primary", name: "Rotation")
        reloaded.setHold(.removedWallpaper, on: "primary")
        try reloaded.applyPlan(plan.id, to: "primary")
        XCTAssertTrue(reloaded.holds.isEmpty, "choosing a playlist is asking for it to run")

        reloaded.setHold(.removedWallpaper, on: "primary")
        reloaded.restore(DisplayPlaylist(), on: "primary")
        XCTAssertTrue(reloaded.holds.isEmpty, "a restored playlist runs again")
    }

    func testAHoldIsPostedOnceAndAnUnknownStoredOneIsIgnored() {
        let store = PlaylistStore(defaults: defaults)
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(
            forName: PlaylistStore.didChangeNotification, object: store, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        store.setHold(.removedWallpaper, on: "primary")
        store.setHold(.removedWallpaper, on: "primary")
        XCTAssertEqual(posts.value, 1, "holding a held display again is not a change")
        store.setHold(nil, on: "primary")
        store.setHold(nil, on: "primary")
        XCTAssertEqual(posts.value, 2)

        defaults.set(["primary": "someFutureReason", "second": "removedWallpaper"], forKey: "WallpaperMachine.playlistHolds")
        XCTAssertEqual(PlaylistStore(defaults: defaults).holds, ["second": .removedWallpaper],
                       "a hold from a newer version leaves the display free instead of stuck")
    }

    private static let roundsKey = "WallpaperMachine.playlistRounds"
    private static let playlistsKey = "WallpaperMachine.playlists"
    private let library = ["a", "b", "c", "d"]

    /// Rewrites the saved playlists behind the store's back, as restoring a backup does.
    private func rewriteSavedPlaylists(_ edit: (inout [String: DisplayPlaylist]) -> Void) throws {
        let data = try XCTUnwrap(defaults.data(forKey: Self.playlistsKey))
        var playlists = try JSONDecoder().decode([String: DisplayPlaylist].self, from: data)
        edit(&playlists)
        defaults.set(try JSONEncoder().encode(playlists), forKey: Self.playlistsKey)
    }

    func testTheShuffleRoundOutlivesTheApp() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle }
        store.recordPick("a", on: "primary", candidates: library)
        store.recordPick("b", on: "primary", candidates: library)

        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.recent["primary"], ["a", "b"])

        reloaded.recordPick("c", on: "primary", candidates: library)
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent["primary"], ["a", "b", "c"],
                       "the round carries on from where the last launch left it")
    }

    func testACompletedRoundIsNotKept() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle }
        for id in library { store.recordPick(id, on: "primary", candidates: library) }
        XCTAssertEqual(store.recent["primary"], [], "the last wallpaper of a round ends it")
        XCTAssertNil(defaults.object(forKey: Self.roundsKey), "a fresh round leaves nothing behind")
        XCTAssertNil(PlaylistStore(defaults: defaults).recent["primary"])
    }

    func testARoundIsDroppedWhenTheSourceCollectionOrderOrModeChanges() {
        let store = PlaylistStore(defaults: defaults)
        let edits: [(display: String, edit: (inout DisplayPlaylist) -> Void)] = [
            ("source", { $0.source = .favorites }),
            ("collection", { $0.collectionID = "collection" }),
            ("order", { $0.order = .sequential }),
            ("mode", { $0.mode = .off }),
        ]
        for display in edits.map(\.display) + ["kept"] {
            store.update(display) { $0.mode = .rotate; $0.order = .shuffle }
            store.recordPick("a", on: display, candidates: library)
        }
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent.count, 5)

        for (display, edit) in edits { store.update(display, edit) }
        store.update("kept") { $0.interval = 60 }
        XCTAssertEqual(store.recent, ["kept": ["a"]], "the running app starts the round over too")
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent, ["kept": ["a"]],
                       "only an edit of what the round is drawn from starts a new one")
    }

    func testEditingTheListLeavesTheRound() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle; $0.source = .list; $0.wallpaperIDs = library }
        for id in ["a", "b", "c"] { store.recordPick(id, on: "primary", candidates: library) }
        store.add(["e"], to: "primary")
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent["primary"], ["a", "b", "c"])
    }

    func testDeletingAWallpaperPrunesTheRoundEvenWhenNoListHeldIt() {
        let store = PlaylistStore(defaults: defaults)
        store.update("everything") { $0.mode = .rotate; $0.order = .shuffle }
        for id in ["a", "b", "c"] { store.recordPick(id, on: "everything", candidates: library) }
        store.forget(["b"])
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent["everything"], ["a", "c"])

        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle; $0.source = .list; $0.wallpaperIDs = library }
        for id in ["a", "c"] { store.recordPick(id, on: "primary", candidates: library) }
        store.forget(["c"])
        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.recent["primary"], ["a"])
        XCTAssertEqual(reloaded.recent["everything"], ["a"])
    }

    func testARoundForADisplayWithoutAShufflePlaylistIsNotRestored() throws {
        let store = PlaylistStore(defaults: defaults)
        for display in ["shuffling", "ghost", "idle", "sequential", "dayNight"] {
            store.update(display) { $0.mode = .rotate; $0.order = .shuffle }
            store.recordPick("a", on: display, candidates: library)
        }
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent.count, 5)

        try rewriteSavedPlaylists {
            $0["ghost"] = nil
            $0["idle"]?.mode = .off
            $0["sequential"]?.order = .sequential
            $0["dayNight"]?.mode = .dayNight
        }
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent, ["shuffling": ["a"]])
    }

    func testARestoredPlaylistFromAnotherSourceDoesNotInheritTheRound() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle; $0.source = .favorites }
        store.update("second") { $0.mode = .rotate; $0.order = .shuffle; $0.source = .favorites }
        store.recordPick("a", on: "primary", candidates: library)
        store.recordPick("a", on: "second", candidates: library)

        try rewriteSavedPlaylists {
            $0["primary"]?.source = .all
            $0["second"]?.collectionID = "collection"
        }
        XCTAssertTrue(PlaylistStore(defaults: defaults).recent.isEmpty,
                      "a round belongs to the wallpapers it was drawn from")
    }

    func testInOrderRotationWritesNoRound() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .sequential }
        store.recordPick("a", on: "primary", candidates: library)
        store.schedule("primary", at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(defaults.object(forKey: Self.roundsKey))
        XCTAssertNil(PlaylistStore(defaults: defaults).recent["primary"])
    }

    func testPickingWallpapersPostsNothingAndAnUnreadableRoundStartsFresh() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle }
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(
            forName: PlaylistStore.didChangeNotification, object: store, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        store.recordPick("a", on: "primary", candidates: library)
        XCTAssertEqual(posts.value, 0, "the panel does not redraw for a pick the scheduler dates anyway")

        let saved = try XCTUnwrap(defaults.data(forKey: Self.roundsKey))
        var future = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        future["themes"] = ["pool": ["x"]]
        defaults.set(try JSONSerialization.data(withJSONObject: future), forKey: Self.roundsKey)
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent["primary"], ["a"],
                       "a field a newer build added does not cost the round")

        for unreadable in [Data("not json".utf8), Data(#"{"playlists":5}"#.utf8), Data("{}".utf8)] {
            defaults.set(unreadable, forKey: Self.roundsKey)
            XCTAssertTrue(PlaylistStore(defaults: defaults).recent.isEmpty)
        }
    }

    func testASavedRoundIsCappedToTheNewestPicks() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle }
        store.recordPick("a", on: "primary", candidates: library)
        let saved = try XCTUnwrap(defaults.data(forKey: Self.roundsKey))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        var playlists = try XCTUnwrap(object["playlists"] as? [String: [String: Any]])
        playlists["primary"]?["ids"] = (0..<3000).map { "wallpaper-\($0)" }
        object["playlists"] = playlists
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: Self.roundsKey)

        let round = try XCTUnwrap(PlaylistStore(defaults: defaults).recent["primary"])
        XCTAssertEqual(round.count, 2048)
        XCTAssertEqual(round.first, "wallpaper-952")
        XCTAssertEqual(round.last, "wallpaper-2999", "the newest picks are the ones kept")
    }

    // MARK: Random Wallpaper's round

    private func pick(
        _ store: PlaylistStore, on display: String = "primary", pool: AutomationCommand.RandomPool = .all,
        from candidates: [String]? = nil, after current: String?, seed: UInt64
    ) -> String? {
        var random = PlaylistPlannerTests.SplitMix(state: seed)
        return store.randomPick(on: display, pool: pool, from: candidates ?? library, after: current, using: &random)
    }

    func testARandomRoundNeverRepeatsTheWallpaperOnScreenAndCyclesThePool() throws {
        for seed in UInt64(0)..<24 {
            defaults.removeObject(forKey: Self.roundsKey)
            let store = PlaylistStore(defaults: defaults)
            var shown: String?
            var picks: [String] = []
            for _ in 0..<12 {
                let next = try XCTUnwrap(pick(store, after: shown, seed: seed &+ UInt64(picks.count)))
                XCTAssertNotEqual(next, shown, "seed \(seed): the wallpaper on screen is never picked")
                store.recordRandomPick(next, on: "primary", pool: .all, candidates: library)
                picks.append(next)
                shown = next
            }
            for round in 0..<3 {
                XCTAssertEqual(Set(picks[round * 4..<round * 4 + 4]), Set(library),
                               "seed \(seed): round \(round) shows every wallpaper once before one repeats")
            }
        }
    }

    func testARandomRoundOutlivesTheAppAndDiffersPerDisplayAndPool() throws {
        let store = PlaylistStore(defaults: defaults)
        store.recordRandomPick("a", on: "primary", pool: .all, candidates: library)
        store.recordRandomPick("b", on: "primary", pool: .all, candidates: library)
        store.recordRandomPick("c", on: "primary", pool: .favorites, candidates: ["c", "d"])
        store.recordRandomPick("d", on: "identity:{x|y}", pool: .all, candidates: library)

        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.randomRounds, [
            "primary|all": ["a", "b"], "primary|favorites": ["c"], "identity:{x|y}|all": ["d"],
        ], "a round is kept for each display and pool, and a display id may hold a bar")
        var onPrimary = Set<String>(), onSecondary = Set<String>(), favorites = Set<String>()
        for seed in UInt64(0)..<32 {
            onPrimary.insert(try XCTUnwrap(pick(reloaded, after: "b", seed: seed)))
            onSecondary.insert(try XCTUnwrap(pick(reloaded, on: "secondary", after: nil, seed: seed)))
            favorites.insert(try XCTUnwrap(pick(reloaded, pool: .favorites, from: ["c", "d"], after: nil, seed: seed)))
        }
        XCTAssertEqual(onPrimary, ["c", "d"], "the round carries on from where the last launch left it")
        XCTAssertEqual(onSecondary, Set(library), "another display has a round of its own")
        XCTAssertEqual(favorites, ["d"], "so does another pool: c is already shown from it")
    }

    func testARandomPickIsRememberedOnlyOnceItHasBeenShown() {
        let store = PlaylistStore(defaults: defaults)
        _ = pick(store, after: "a", seed: 1)
        XCTAssertTrue(store.randomRounds.isEmpty, "picking alone takes nothing out of the round")
        XCTAssertNil(defaults.object(forKey: "WallpaperMachine.playlistRounds"))
    }

    func testARandomPickNeedsAnotherWallpaperToChooseFrom() {
        let store = PlaylistStore(defaults: defaults)
        XCTAssertNil(pick(store, from: ["a"], after: "a", seed: 1), "the only wallpaper is the one on screen")
        XCTAssertNil(pick(store, from: [], after: nil, seed: 1))
        XCTAssertEqual(pick(store, from: ["a"], after: nil, seed: 1), "a", "an empty display takes the only wallpaper")
        XCTAssertEqual(pick(store, from: ["a"], after: "gone", seed: 1), "a")
    }

    func testTheRandomRoundIsSeparateFromThePlaylistRound() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0.mode = .rotate; $0.order = .shuffle }
        store.recordPick("a", on: "primary", candidates: library)
        store.recordRandomPick("b", on: "primary", pool: .all, candidates: library)
        XCTAssertEqual(store.recent["primary"], ["a"], "Random does not disturb the shuffled playlist")
        XCTAssertEqual(store.randomRounds["primary|all"], ["b"])

        let reloaded = PlaylistStore(defaults: defaults)
        XCTAssertEqual(reloaded.recent["primary"], ["a"])
        XCTAssertEqual(reloaded.randomRounds["primary|all"], ["b"])

        // Editing or switching off the playlist starts its round over, and Random keeps its own.
        store.update("primary") { $0.source = .favorites }
        XCTAssertNil(store.recent["primary"])
        XCTAssertEqual(PlaylistStore(defaults: defaults).randomRounds["primary|all"], ["b"])
        store.update("primary") { $0.mode = .off }
        store.recordPick("c", on: "primary", candidates: library)
        XCTAssertEqual(PlaylistStore(defaults: defaults).randomRounds["primary|all"], ["b"])
    }

    func testARandomRoundIsKeptWithoutAnyPlaylistAndGoneOnceFinished() {
        let store = PlaylistStore(defaults: defaults)
        store.recordRandomPick("a", on: "primary", pool: .all, candidates: library)
        XCTAssertNotNil(defaults.object(forKey: Self.roundsKey), "a Random round alone is worth saving")

        for id in ["b", "c", "d"] { store.recordRandomPick(id, on: "primary", pool: .all, candidates: library) }
        XCTAssertTrue(store.randomRounds.isEmpty, "the last wallpaper of a round ends it")
        XCTAssertNil(defaults.object(forKey: Self.roundsKey), "a fresh round leaves nothing behind")
    }

    func testDeletingAWallpaperPrunesTheRandomRound() {
        let store = PlaylistStore(defaults: defaults)
        for id in ["a", "b"] { store.recordRandomPick(id, on: "primary", pool: .all, candidates: library) }
        store.recordRandomPick("c", on: "primary", pool: .favorites, candidates: ["c", "d"])
        store.forget(["b"])
        XCTAssertEqual(PlaylistStore(defaults: defaults).randomRounds, ["primary|all": ["a"], "primary|favorites": ["c"]])
        store.forget(["a", "c"])
        XCTAssertTrue(store.randomRounds.isEmpty)
        XCTAssertNil(defaults.object(forKey: Self.roundsKey))
    }

    func testRandomPicksPostNothingAndAnUnreadableOrForeignRoundStartsFresh() throws {
        let store = PlaylistStore(defaults: defaults)
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(
            forName: PlaylistStore.didChangeNotification, object: store, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        store.recordRandomPick("a", on: "primary", pool: .all, candidates: library)
        XCTAssertEqual(posts.value, 0, "nothing on screen depends on a Random round")

        func saved(_ random: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["random": random])
        }
        let known: [String: Any] = ["signature": "all", "ids": ["a"]]
        let cases: [(name: String, data: Data, expected: [String: [String]])] = try [
            ("a known round", saved(["primary|all": known]), ["primary|all": ["a"]]),
            ("a pool this build does not have", saved(["primary|weekly": ["signature": "weekly", "ids": ["a"]]]), [:]),
            ("a key without a pool", saved(["primary": known]), [:]),
            ("a signature that is not the pool's", saved(["primary|all": ["signature": "favorites", "ids": ["a"]]]), [:]),
            ("an empty round", saved(["primary|all": ["signature": "all", "ids": [String]()]]), [:]),
            ("a round that is not one", saved(["primary|all": 5]), [:]),
            ("a field of the wrong kind", saved(5), [:]),
        ]
        for item in cases {
            defaults.set(item.data, forKey: Self.roundsKey)
            XCTAssertEqual(PlaylistStore(defaults: defaults).randomRounds, item.expected, item.name)
        }
        for unreadable in [Data("not json".utf8), Data("{}".utf8)] {
            defaults.set(unreadable, forKey: Self.roundsKey)
            XCTAssertTrue(PlaylistStore(defaults: defaults).randomRounds.isEmpty)
        }
    }

    func testASavedRandomRoundIsCappedToTheNewestPicks() throws {
        let ids = (0..<3000).map { "wallpaper-\($0)" }
        defaults.set(try JSONSerialization.data(withJSONObject: [
            "random": ["primary|all": ["signature": "all", "ids": ids]],
        ]), forKey: Self.roundsKey)

        let round = try XCTUnwrap(PlaylistStore(defaults: defaults).randomRounds["primary|all"])
        XCTAssertEqual(round.count, 2048)
        XCTAssertEqual(round.first, "wallpaper-952")
        XCTAssertEqual(round.last, "wallpaper-2999")
    }

    func testInvalidPlanNamesLeaveSavedPlanAndDisplayUnchanged() throws {
        let store = PlaylistStore(defaults: defaults)
        let plan = try store.savePlan(from: "primary", name: "Valid")
        XCTAssertThrowsError(try store.renamePlan(plan.id, name: " \n "))
        XCTAssertThrowsError(try store.savePlan(from: "primary", name: String(repeating: "x", count: 129)))
        XCTAssertEqual(store.plans, [plan])
        XCTAssertEqual(PlaylistStore(defaults: defaults).plans, [plan])
    }

    func testChangingSmartQueryClearsShuffleRoundAndUpdatesSavedSignature() {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") {
            $0.mode = .rotate
            $0.source = .smart
            $0.order = .shuffle
            $0.smartQuery = SmartPlaylistQuery(requiredTags: ["Calm"])
        }
        store.recordPick("a", on: "primary", candidates: ["a", "b"])
        XCTAssertEqual(PlaylistStore(defaults: defaults).recent["primary"], ["a"])

        store.update("primary") {
            $0.smartQuery = SmartPlaylistQuery(requiredTags: ["Energetic"])
        }
        XCTAssertNil(store.recent["primary"])
        XCTAssertNil(PlaylistStore(defaults: defaults).recent["primary"])
    }

    func testSleepTimerSetsDeadlinePostsDedicatedNotificationAndIsSessionOnly() {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PlaylistStore(defaults: defaults, now: { now })
        let playlistPosts = PostCount()
        let sleepPosts = PostCount()
        let t1 = NotificationCenter.default.addObserver(forName: PlaylistStore.didChangeNotification, object: store, queue: nil) { _ in
            playlistPosts.value += 1
        }
        let t2 = NotificationCenter.default.addObserver(forName: PlaylistStore.sleepTimerDidChangeNotification, object: store, queue: nil) { _ in
            sleepPosts.value += 1
        }
        defer {
            NotificationCenter.default.removeObserver(t1)
            NotificationCenter.default.removeObserver(t2)
        }

        store.setSleepTimer(minutes: 30)
        XCTAssertEqual(store.sleepTimerEnd, now.addingTimeInterval(30 * 60))
        XCTAssertEqual(sleepPosts.value, 1)
        XCTAssertEqual(playlistPosts.value, 0, "sleep timer never triggers a playlist rotation change")
        XCTAssertNil(PlaylistStore(defaults: defaults).sleepTimerEnd, "sleep timer is session-only")

        now.addTimeInterval(60)
        store.setSleepTimer(minutes: nil)
        XCTAssertNil(store.sleepTimerEnd)
        XCTAssertEqual(sleepPosts.value, 2)
    }

    // MARK: What an edit and a deleted wallpaper change

    /// Runs `body` and answers how many times the store posted its change notification meanwhile.
    private func posts(of store: PlaylistStore, during body: () throws -> Void) rethrows -> Int {
        let posts = PostCount()
        let token = NotificationCenter.default.addObserver(
            forName: PlaylistStore.didChangeNotification, object: store, queue: nil
        ) { _ in posts.value += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        try body()
        return posts.value
    }

    /// Field by field: a new mode, trigger, interval or day and night time starts a fresh wait, and
    /// a new mode, source, collection, order or (on a smart playlist) query starts a fresh round.
    func testEditingAFieldRestartsTheDeadlineTheRoundBothOrNeither() {
        let store = PlaylistStore(defaults: defaults)
        let due = Date(timeIntervalSince1970: 1_800_000_000)
        for (index, row) in DisplayPlaylistFixtures.fieldEdits.enumerated() {
            let display = "display-\(index)"
            store.update(display) { $0 = row.playlistBefore }
            store.schedule(display, at: due)
            store.recordPick("a", on: display, candidates: library)
            let posted = posts(of: store) { store.update(display, row.edit) }
            XCTAssertEqual(posted, 1, row.name)
            XCTAssertEqual(store.nextChange[display] == nil, row.restartsDeadline, "\(row.name): the deadline")
            XCTAssertEqual(store.recent[display] == nil, row.restartsRound, "\(row.name): the round")
        }
    }

    /// What an observer of the store's notification finds for a display when it is posted.
    private struct Posted: Equatable {
        var playlist: DisplayPlaylist
        var saved: DisplayPlaylist
        var revision: UInt64?
        var hold: PlaylistStore.Hold?
        var nextChange: Date?
        var round: [String]?
    }

    private func found(for display: String, in store: PlaylistStore) -> Posted {
        Posted(
            playlist: store.playlist(for: display), saved: PlaylistStore(defaults: defaults).playlist(for: display),
            revision: store.revisions[display], hold: store.holds[display],
            nextChange: store.nextChange[display], round: store.recent[display])
    }

    /// The scheduler and the panel read the store when it posts. By then an edit has detached the
    /// saved playlist, moved the revision on, ended the wait of a playlist turned off, and dropped
    /// the deadline and the round, and all of it is saved.
    func testAnEditHasEveryEffectByTheTimeItIsPosted() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0 = DisplayPlaylistFixtures.rotation() }
        let plan = try store.savePlan(from: "primary", name: "Rotation")
        try store.applyPlan(plan.id, to: "primary")
        store.setHold(.removedWallpaper, on: "primary")
        store.schedule("primary", at: Date(timeIntervalSince1970: 1_800_000_000))
        store.recordPick("a", on: "primary", candidates: library)
        let revision = try XCTUnwrap(store.revisions["primary"])
        XCTAssertEqual(store.playlist(for: "primary").planID, plan.id)

        let posted = PostRecorder { self.found(for: "primary", in: store) }
        let token = NotificationCenter.default.addObserver(
            forName: PlaylistStore.didChangeNotification, object: store, queue: nil
        ) { _ in posted.record() }
        defer { NotificationCenter.default.removeObserver(token) }
        store.update("primary") { $0.mode = .off }

        let off = DisplayPlaylistFixtures.rotation { $0.mode = .off }
        XCTAssertEqual(posted.values, [Posted(playlist: off, saved: off, revision: revision + 1)])
    }

    /// A deleted wallpaper leaves the list and the day and night choice of every display that
    /// named it, and only those displays get a new revision.
    func testADeletedWallpaperLeavesTheDisplaysThatNamedItAndOnlyTheirRevisionsMoveOn() {
        let store = PlaylistStore(defaults: defaults)
        let removals = DisplayPlaylistFixtures.removals
        for removal in removals { store.update(removal.name) { $0 = removal.playlist } }
        let before = store.revisions

        XCTAssertEqual(posts(of: store) { store.forget(["gone"]) }, 1, "one notification for all of them")
        for removal in removals {
            XCTAssertEqual(store.playlist(for: removal.name), removal.kept, removal.name)
            let moved: UInt64 = removal.kept == removal.playlist ? 0 : 1
            XCTAssertEqual(store.revisions[removal.name], before[removal.name].map { $0 + moved },
                           "\(removal.name): its revision")
        }
        XCTAssertEqual(PlaylistStore(defaults: defaults).playlists, store.playlists, "and it is saved")
    }

    /// A saved playlist loses the wallpaper the same way. It has no revision, and no display's
    /// revision moves for it.
    func testADeletedWallpaperLeavesTheSavedPlaylistsThatNamedItAndNoRevisionMoves() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0 = DisplayPlaylistFixtures.rotation() }
        let removals = DisplayPlaylistFixtures.removals
        for removal in removals { try store.savePlan(name: removal.name, playlist: removal.playlist) }
        let before = store.revisions

        XCTAssertEqual(posts(of: store) { store.forget(["gone"]) }, 1)
        XCTAssertEqual(store.plans.map(\.playlist), removals.map(\.kept))
        XCTAssertEqual(PlaylistStore(defaults: defaults).plans, store.plans, "the saved playlists are written too")
        XCTAssertEqual(store.revisions, before)
    }

    /// Deleting a wallpaper no playlist names is not a change of any playlist: nothing is posted
    /// and no revision moves, even when a shuffle round had shown it.
    func testAWallpaperNoPlaylistNamesIsForgottenWithoutAChange() throws {
        let store = PlaylistStore(defaults: defaults)
        store.update("primary") { $0 = DisplayPlaylistFixtures.rotation() }
        try store.savePlan(name: "Rotation", playlist: DisplayPlaylistFixtures.rotation { $0.wallpaperIDs = ["a"] })
        store.recordPick("gone", on: "primary", candidates: library + ["gone"])
        let before = store.revisions

        XCTAssertEqual(posts(of: store) { store.forget(["gone"]) }, 0)
        XCTAssertEqual(store.revisions, before)
        XCTAssertEqual(store.recent["primary"], [], "the round still forgets it")
    }
}

private final class PostCount: @unchecked Sendable {
    var value = 0
}

/// Keeps what `read` answers each time the store posts.
private final class PostRecorder<Value>: @unchecked Sendable {
    private let read: @MainActor () -> Value
    private(set) var values: [Value] = []

    init(_ read: @escaping @MainActor () -> Value) {
        self.read = read
    }

    func record() {
        MainActor.assumeIsolated { values.append(read()) }
    }
}
