import AppKit
import Observation
import XCTest

@testable import WallpaperMachine

/// The Installed page's model: what it restores and reports, which part of the library is on
/// show, the rows it lists, the selection and its batch actions, and the import pill.
@MainActor
final class InstalledBrowserModelTests: PanelTestCase {
  /// A library of `count` wallpapers titled "w00", "w01", ... with no pictures, loaded.
  private func installNames(_ panel: PanelFixture, count: Int = 8) async throws {
    try panel.installLibrary(
      (0..<count).map { LibrarySpec(String(format: "w%02d", $0), kind: .projectScene, preview: .none) })
    try await panel.loadLibrary()
    try await panel.settleLibrary()
  }

  private func wait(
    _ panel: PanelFixture, _ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool
  ) async throws {
    do { try await panel.waitUntil(timeout: timeout, condition) } catch {
      XCTFail("Timed out waiting for \(what)")
      throw error
    }
  }

  /// Waits until the model has asked `clock` for a timer; a failure says so instead of hanging.
  private func timerRequested(_ clock: ManualSleeper, _ what: String = "a timer") async throws {
    let deadline = Date().addingTimeInterval(10)
    while clock.pendingCount == 0 {
      guard Date() < deadline else {
        XCTFail("The model never asked for \(what)")
        throw WorkshopFailure(message: "no timer")
      }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private func titles(_ model: InstalledBrowserModel) -> [String] { model.visibleRows.map(\.title) }

  // MARK: Restoring and reporting

  func testAWindowComesBackToTheFiltersTheLastOneLeftAndDropsStaleTagsOnceTheLibraryLoaded() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    panel.navigation.viewState = PanelViewState(
      installed: .init(
        text: "cat", sort: "size", descending: false, tags: ["Approved", "Gone", "Approved"],
        excludedTags: ["Web", "Nowhere", "Web"]),
      scroll: ["installed": 321, "discover": 55])
    let model = panel.controller.library
    XCTAssertEqual(model.filter.text, "cat")
    XCTAssertEqual(model.sort, .size)
    XCTAssertFalse(model.descending, "the direction restores as it was, not as the key starts")
    XCTAssertEqual(model.filter.requiredTags, ["Approved", "Gone"], "each tag once")
    XCTAssertEqual(model.filter.excludedTags, ["Web", "Nowhere"])
    XCTAssertEqual(model.scrollOffset, 321)

    model.dropStaleRestoredTags()
    XCTAssertEqual(model.filter.requiredTags, ["Approved", "Gone"], "nothing is dropped while the library has not loaded")

    try panel.installLibrary([LibrarySpec("one", approved: true, preview: .none)])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    model.dropStaleRestoredTags()
    XCTAssertEqual(model.filter.requiredTags, ["Approved"], "a tag no wallpaper carries would empty the grid")
    XCTAssertEqual(model.filter.excludedTags, ["Web", "Nowhere"], "excluded tags only hide, so they stay")
    XCTAssertEqual(panel.navigation.viewState?.installed.tags, ["Approved"], "and the drop is reported")
  }

  func testTagsTheUserTickedAfterTheRestoreAreNeverDropped() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    panel.navigation.viewState = PanelViewState(installed: .init(tags: ["Gone"]))
    let model = panel.controller.library
    model.setRequired("Customizable", true)
    try panel.installLibrary([LibrarySpec("one", preview: .none)])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    model.dropStaleRestoredTags()
    XCTAssertEqual(model.filter.requiredTags, ["Customizable"])
  }

  func testAReopenedPanelComesBackToWhatTheClosedOneLeft() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.setSort(.added)
    model.toggleSortDirection()
    model.setRequired("Approved", true)
    model.setIncluded("Questionable", false)
    model.setText("nat")
    model.scrolled(to: 480)
    model.flushViewState()

    let reopened = panel.buildController().library
    XCTAssertEqual(reopened.filter.text, "nat")
    XCTAssertEqual(reopened.sort, .added)
    XCTAssertFalse(reopened.descending)
    XCTAssertEqual(reopened.filter.requiredTags, ["Approved"])
    XCTAssertEqual(reopened.filter.excludedTags, ["Questionable"])
    XCTAssertEqual(reopened.scrollOffset, 480)
    XCTAssertTrue(reopened.selection.isEmpty, "the selection does not outlive the window")
    XCTAssertFalse(reopened.isSelecting)
  }

  func testChoicesAreReportedAtOnceTypingAndScrollingAboutEvery400msAndOtherPagesScrollStays() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    panel.navigation.viewState = PanelViewState(scroll: ["discover": 55])
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    func reported() -> PanelViewState? { panel.navigation.viewState }

    model.setSort(.size)
    XCTAssertEqual(reported()?.installed.sort, "size", "a menu choice reports at once")
    model.toggleSortDirection()
    XCTAssertEqual(reported()?.installed.descending, false)
    model.setRequired("Approved", true)
    XCTAssertEqual(reported()?.installed.tags, ["Approved"])
    XCTAssertEqual(reported()?.scroll["discover"], 55, "another page's offset is not lost")

    model.setText("a")
    model.setText("ab")
    model.setText("abc")
    XCTAssertEqual(reported()?.installed.text, "", "typing waits for a pause")
    try await timerRequested(clock)
    XCTAssertEqual(clock.requested, [.milliseconds(400)], "a burst of typing sets one timer")
    clock.fireNext()
    try await panel.waitUntil { reported()?.installed.text == "abc" }

    model.scrolled(to: 250.4)
    XCTAssertEqual(reported()?.scroll["installed"], 0)
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil { reported()?.scroll["installed"] == 250 }

    model.setText("abcd")
    model.flushViewState()
    XCTAssertEqual(reported()?.installed.text, "abcd", "hiding the window reports what waits")
    clock.fireAll()
    try await panel.quiet()
    XCTAssertEqual(reported()?.installed.text, "abcd")
  }

  func testATextOverTheLimitIsReportedEmptyAndAnOutOfRangeReportIsNotKept() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.setSort(.type)
    model.setText(String(repeating: "x", count: 201))
    model.reportViewState()
    XCTAssertEqual(panel.navigation.viewState?.installed.text, "", "no text is more honest than a cut one")
    XCTAssertEqual(model.filter.text.count, 201, "the field itself keeps what was typed")
  }

  // MARK: Which part of the library is on show

  func testFavoritesIsTheFavoriteFilterAndTheSearchAndSortStayWhenTheViewChanges() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 5)
    panel.controller.favoriteIDs = ["w01", "w03"]
    model.setSort(.favorites)
    model.setText("w")
    model.setRequired("Customizable", true)
    model.setRequired("Customizable", false)

    XCTAssertEqual(model.scope, .all)
    model.show(.favorites)
    XCTAssertEqual(model.scope, .favorites)
    XCTAssertTrue(model.showsFavorites)
    XCTAssertEqual(titles(model), ["w01", "w03"])
    XCTAssertEqual(model.filterCount, 1, "Favorites is the library's own Favorite filter")
    XCTAssertEqual(model.filter.text, "w")
    XCTAssertEqual(model.sort, .favorites)
    XCTAssertEqual(model.scrollToTopCount, 1, "choosing a view starts at the top")

    model.show(.all)
    XCTAssertEqual(model.scope, .all)
    XCTAssertEqual(titles(model).count, 5)
    XCTAssertEqual(model.filterCount, 0)
    XCTAssertEqual(model.filter.text, "w", "the search is not part of the view")
  }

  func testChoosingAViewStartsAtTheTopEvenForAGridThatIsNotBuiltYet() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.sleep = ManualSleeper().closure
    try await installNames(panel, count: 5)
    model.scrolled(to: 3000)
    model.reportViewState()
    XCTAssertEqual(panel.navigation.viewState?.scroll["installed"], 3000)

    // Chosen from another page, where no grid exists to hear `scrollToTopCount`: the grid made on
    // the way back restores `scrollOffset`, so that is where the top must be.
    model.show(.favorites)
    XCTAssertEqual(model.scrollOffset, 0, "the next grid starts at the top")
    XCTAssertEqual(
      panel.navigation.viewState?.scroll["installed"], 0, "and so does the next window")

    // The same from an empty collection, whose empty state stands where the grid would be.
    let quiet = try panel.collections.create(name: "Quiet", wallpaperIDs: [])
    model.show(.collection(quiet.id))
    XCTAssertNotNil(model.emptyState)
    model.scrolled(to: 800)
    model.show(.all)
    XCTAssertEqual(model.scrollOffset, 0)
  }

  func testTickingFavoritesInTheFiltersFlipsTheViewToo() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.setRequired("Favorite", true)
    XCTAssertEqual(model.scope, .favorites)
    model.setRequired("Favorite", false)
    XCTAssertEqual(model.scope, .all)
  }

  func testACollectionIsAViewToo() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 5)
    let night = try panel.collections.create(name: "Night", wallpaperIDs: ["w02", "w04", "stale"])
    model.show(.favorites)
    model.show(.collection(night.id))
    XCTAssertEqual(model.scope, .collection(night.id))
    XCTAssertFalse(model.showsFavorites)
    XCTAssertFalse(model.filter.requiredTags.contains("Favorite"), "choosing a collection leaves Favorites")
    XCTAssertEqual(titles(model), ["w02", "w04"], "stale members are not wallpapers")
    XCTAssertEqual(model.shownCollection?.name, "Night")
    XCTAssertEqual(model.filterCount, 1, "the collection counts as a filter")

    model.show(.collection("unknown"))
    XCTAssertEqual(model.scope, .collection(night.id), "a collection that is not there is ignored")

    try panel.collections.delete(night.id)
    XCTAssertEqual(model.scope, .all, "a deleted collection takes the view back to everything")
    XCTAssertEqual(model.filterCount, 0)
    XCTAssertEqual(titles(model).count, 5)
  }

  func testAnEmptyCollectionIsEmptyNotFilteredAwayAndShowAllLeavesIt() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 3)
    let empty = try panel.collections.create(name: "Quiet", wallpaperIDs: [])
    model.show(.collection(empty.id))
    XCTAssertEqual(model.emptyState, .emptyCollection(name: "Quiet"))
    model.setText("zzz")
    model.setRequired("Customizable", true)
    XCTAssertEqual(
      model.emptyState, .emptyCollection(name: "Quiet"),
      "a search and a filter set on an empty collection are not why it shows nothing")
    model.setText("")
    model.setRequired("Customizable", false)
    XCTAssertEqual(model.emptyState, .emptyCollection(name: "Quiet"))
    model.showAllWallpapers()
    XCTAssertNil(model.emptyState)
    XCTAssertEqual(titles(model).count, 3)
  }

  func testEmptyFavoritesShowsItsOwnStateIgnoresStaleFavoriteIDsAndReturnsToAll() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 3)
    // A stale favorite id whose wallpaper is no longer installed does not count.
    panel.controller.favoriteIDs = ["ghost"]

    model.show(.favorites)
    XCTAssertEqual(model.scope, .favorites)
    XCTAssertEqual(model.emptyState, .emptyFavorites)
    XCTAssertEqual(model.filterCount, 1, "sidebar Clear still sees Favorites")
    XCTAssertEqual(model.narrowingFilterCount, 0, "Filter button badge excludes the Favorites view scope")
    XCTAssertEqual(model.filterButtonValue, L("Collapsed"))

    model.setRequired("Customizable", true)
    XCTAssertEqual(model.emptyState, .emptyFavorites, "extra filters still report empty Favorites while none exist")
    XCTAssertEqual(model.narrowingFilterCount, 1)
    XCTAssertEqual(model.filterButtonValue, "\(L("1 active")), \(L("Collapsed"))")

    model.setRequired("Customizable", false)
    model.showAllWallpapers()
    XCTAssertEqual(model.scope, .all)
    XCTAssertNil(model.emptyState)
    XCTAssertEqual(titles(model).count, 3)

    // With an installed favorite, an extra filter that hides it reports filters instead of emptyFavorites.
    panel.controller.favoriteIDs = ["w00"]
    model.show(.favorites)
    XCTAssertNil(model.emptyState)
    model.setRequired("Customizable", true)
    XCTAssertEqual(model.emptyState, .filters(count: 2))
  }

  func testACollectionScopePersistsAcrossReopenAndFallsBackWhenDeleted() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    let night = try panel.collections.create(name: "Night", wallpaperIDs: ["w01", "w03"])

    model.show(.collection(night.id))
    XCTAssertEqual(panel.navigation.viewState?.installed.collectionID, night.id)
    XCTAssertEqual(model.narrowingFilterCount, 0, "Filter button badge excludes the collection view scope")
    XCTAssertEqual(model.filterButtonValue, L("Collapsed"))

    // The model holds its controller unowned, so each reopened controller is kept alive while asked.
    let reopenedController = panel.buildController()
    let reopened = reopenedController.library
    XCTAssertEqual(reopened.scope, .collection(night.id))
    XCTAssertEqual(reopened.shownCollection?.id, night.id)
    XCTAssertEqual(titles(reopened), ["w01", "w03"])

    // If the collection is deleted before the next window opens, fall back gracefully to All wallpapers.
    try panel.collections.delete(night.id)
    let afterDeleteController = panel.buildController()
    let afterDelete = afterDeleteController.library
    XCTAssertEqual(afterDelete.scope, .all)
    XCTAssertNil(afterDelete.filter.collectionID)
    XCTAssertEqual(titles(afterDelete).count, 4)
    withExtendedLifetime((reopenedController, afterDeleteController)) {}
  }

  // MARK: Header and summary

  func testOnlyASearchOrAFilterNarrowsTheViewTheSidebarLights() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    try await installNames(panel, count: 4)
    let model = panel.controller.library
    XCTAssertFalse(model.narrowsView, "All wallpapers is the whole view, which the subtitle counts")
    model.show(.favorites)
    XCTAssertFalse(model.narrowsView, "Favorites is a view of its own")
    let night = try panel.collections.create(name: "Night", wallpaperIDs: ["w01"])
    model.show(.collection(night.id))
    XCTAssertFalse(model.narrowsView, "and so is a collection")
    model.setText("w0")
    XCTAssertTrue(model.narrowsView, "a search leaves part of it")
    model.setText("")
    model.setRequired("Approved", true)
    XCTAssertTrue(model.narrowsView, "and so does a filter")
    model.show(.favorites)
    XCTAssertTrue(model.narrowsView, "also beside Favorites")
  }

  func testTheNarrowHeadersSortMenuSetsTheDirectionAndReportsIt() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.setSort(.title)
    XCTAssertFalse(model.descending)
    model.setDescending(true)
    XCTAssertTrue(model.descending)
    XCTAssertEqual(panel.navigation.viewState?.installed.descending, true, "a menu choice reports at once")
    model.setDescending(true)
    XCTAssertTrue(model.descending, "choosing the direction already in effect keeps it")
    model.setDescending(false)
    XCTAssertFalse(model.descending)
  }

  func testTheFilterButtonSaysHowManyFiltersApplyAndWhetherTheSidebarIsOpen() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    XCTAssertEqual(model.filterButtonValue, L("Collapsed"))
    panel.controller.shell.setFiltersShown(true)
    XCTAssertEqual(model.filterButtonValue, L("Expanded"))
    model.setRequired("Approved", true)
    model.setIncluded("Web", false)
    XCTAssertEqual(model.filterButtonValue, "\(L("2 active")), \(L("Expanded"))")
    panel.controller.shell.setFiltersShown(false)
    XCTAssertEqual(model.filterButtonValue, "\(L("2 active")), \(L("Collapsed"))")
  }

  func testTheSummaryIsSaidOnceItSettlesAsTheWebPanelsLiveRegionWas() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    panel.show()
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    var spoken: [String] = []
    model.announce = { spoken.append($0) }
    try await installNames(panel, count: 4)
    XCTAssertEqual(model.summary, L("4 wallpapers"))

    // A sweep across three tiles: three changes, one announcement of where it ended.
    for id in ["w00", "w01", "w02"] {
      model.toggleChecked(id)
      model.summaryChanged()
    }
    XCTAssertEqual(model.summary, L("3 selected"))
    try await timerRequested(clock, "the settling delay")
    XCTAssertEqual(clock.requested.last, InstalledBrowserModel.summaryDelay)
    clock.fireAll()
    try await panel.waitUntil { !spoken.isEmpty }
    try await panel.quiet()
    XCTAssertEqual(spoken, [L("3 selected")], "superseded changes are never said")

    // Typing waits on the same clock to report the text: two timers, the summary's among them.
    model.clearSelection()
    model.setText("w0")
    model.summaryChanged()
    await clock.waitUntilPending(2)
    clock.fireAll()
    try await panel.waitUntil { spoken.count == 2 }
    XCTAssertEqual(spoken.last, L("4 wallpapers"), "the count of what the grid shows")

    model.setText("w01")
    XCTAssertEqual(model.summary, L("1 wallpaper"))
    model.setText("nothing")
    XCTAssertNil(model.summary, "an empty grid's own empty state says why")

    model.setText("")
    model.summaryChanged()
    await clock.waitUntilPending(2)
    panel.hide()
    clock.fireAll()
    try await panel.quiet()
    XCTAssertEqual(spoken.count, 2, "a hidden window says nothing")
  }

  // MARK: Rows

  func testRowsAreFilteredAndSortedAndFollowFavoritesAndTheLibrary() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try panel.installLibrary([
      LibrarySpec("a", "Zebra", kind: .video, tags: ["Nature"], preview: .none),
      LibrarySpec("b", "Apple", kind: .projectScene, tags: ["Anime"], approved: true, preview: .none),
      LibrarySpec("c", "Mango", kind: .webpage, preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()

    XCTAssertEqual(titles(model), ["Apple", "Mango", "Zebra"])
    model.setSort(.type)
    XCTAssertEqual(titles(model), ["Apple", "Zebra", "Mango"], "Scene, Video, Web")
    model.setSort(.favorites)
    panel.controller.favoriteIDs = ["c"]
    XCTAssertEqual(titles(model), ["Mango", "Apple", "Zebra"], "a favorite made now moves up at once")
    model.setSort(.title)
    model.setRequired("Approved", true)
    XCTAssertEqual(titles(model), ["Apple"])
    model.clearFilters()
    model.setText("nature")
    XCTAssertEqual(titles(model), ["Zebra"], "the text reads the manifest's tags too")
    model.setIncluded("Nature", false)
    XCTAssertEqual(titles(model), [])
    XCTAssertEqual(model.emptyState, .searchAndFilters)
    model.clearSearchAndFilters()
    XCTAssertEqual(titles(model).count, 3)
    XCTAssertNil(model.emptyState)
  }

  func testTheSearchTextSurvivesALibraryChange() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    model.setText("w0")
    try panel.installLibrary(
      (0..<5).map { LibrarySpec(String(format: "w%02d", $0), preview: .none) })
    XCTAssertEqual(model.filter.text, "w0", "a snapshot never disturbs what is being typed")
    XCTAssertEqual(titles(model).count, 5)
  }

  func testLastUsedFollowsTheHistoryAndTheSearchReadsDescriptionsLinksAndCollectionNames()
    async throws
  {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try panel.installLibrary([
      LibrarySpec("2077200001", "Zebra", preview: .none),
      LibrarySpec("b", "Apple", preview: .none, description: "A café at night"),
      LibrarySpec("c", "Mango", preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()

    model.setSort(.lastUsed)
    XCTAssertEqual(titles(model), ["Apple", "Mango", "Zebra"], "nothing used yet, so by name")
    panel.store.history.recordSwitch(from: nil, to: "c", on: "primary")
    XCTAssertEqual(
      titles(model), ["Mango", "Apple", "Zebra"], "a wallpaper put on a display moves to the front")

    model.setText("CAFE")
    XCTAssertEqual(titles(model), ["Apple"], "the manifest's description counts, its accent folded")
    model.setText("https://steamcommunity.com/sharedfiles/filedetails/?id=2077200001")
    XCTAssertEqual(titles(model), ["Zebra"], "a Workshop link finds its item")
    _ = try panel.collections.create(name: "Fruit", wallpaperIDs: ["b", "c"])
    model.setText("fruit")
    XCTAssertEqual(titles(model), ["Mango", "Apple"], "a collection's name finds its wallpapers")
  }

  func testEnergyUseSortFollowsBackgroundRatingsAndRestoresAcrossReopen() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    panel.controller.start()
    let ratings = WallpaperEnergyRatings(file: panel.root.appendingPathComponent("EnergyRatings.json"))
    panel.store.wallpaperEnergyRatings = ratings
    let conditions = WallpaperEnergyConditions(displays: 1, frameRateCap: 60, renderScale: 1)
    ratings.record(.init(wallpaperID: "a", conditions: conditions), milliwatts: 800, seconds: 180)
    // Below minimumSeconds: not yet shown in the inspector, so it must sort as unrated.
    ratings.record(.init(wallpaperID: "b", conditions: conditions), milliwatts: 5_000, seconds: 60)
    ratings.record(.init(wallpaperID: "c", conditions: conditions), milliwatts: 2_500, seconds: 180)

    let model = panel.controller.library
    try panel.installLibrary([
      LibrarySpec("a", "Alpha", kind: .projectScene, preview: .none),
      LibrarySpec("b", "Beta", kind: .projectScene, preview: .none),
      LibrarySpec("c", "Gamma", kind: .projectScene, preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()

    model.setSort(.energy)
    XCTAssertEqual(titles(model), ["Gamma", "Alpha", "Beta"], "heaviest first, under-threshold unrated last")
    model.toggleSortDirection()
    XCTAssertEqual(titles(model), ["Alpha", "Gamma", "Beta"], "lightest first, unrated still last")
    model.toggleSortDirection()
    XCTAssertEqual(titles(model), ["Gamma", "Alpha", "Beta"])

    // Returning to the window after Beta finishes its minimum measurement re-sorts immediately.
    ratings.record(.init(wallpaperID: "b", conditions: conditions), milliwatts: 5_000, seconds: 120)
    panel.controller.windowDidBecomeKey()
    XCTAssertEqual(titles(model), ["Beta", "Gamma", "Alpha"], "newly rated Beta moves to the front")

    let saved = try XCTUnwrap(panel.navigation.viewState)
    XCTAssertEqual(saved.installed.sort, "energy")
    XCTAssertTrue(saved.installed.descending)
    let reopened = try makeController()
    defer { Task { await reopened.shutdown() } }
    reopened.navigation.viewState = saved
    XCTAssertEqual(reopened.controller.library.sort, .energy)
    XCTAssertTrue(reopened.controller.library.descending)
  }

  func testMostUsedSortFollowsUsageUpdatesRefreshesOnReturnAndRestoresAcrossReopen() async throws {
    var clock: TimeInterval = 100
    let usage = WallpaperUsageStore(now: { clock })
    let panel = try makeController(usage: usage)
    defer { Task { await panel.shutdown() } }
    panel.controller.start()

    try panel.installLibrary([
      LibrarySpec("a", "Alpha", kind: .projectScene, preview: .none),
      LibrarySpec("b", "Beta", kind: .projectScene, preview: .none),
      LibrarySpec("c", "Gamma", kind: .projectScene, preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()

    let model = panel.controller.library
    model.setSort(.mostUsed)
    XCTAssertEqual(titles(model), ["Alpha", "Beta", "Gamma"], "nothing used yet, so by name")

    usage.recordActivations(["c"])
    usage.syncActive(["c"], tracking: true)
    clock += 600
    usage.syncActive(["a"], tracking: true)
    usage.recordActivations(["a"])
    clock += 120
    XCTAssertEqual(titles(model), ["Gamma", "Alpha", "Beta"], "most used first, unused last")

    model.toggleSortDirection()
    XCTAssertEqual(titles(model), ["Alpha", "Gamma", "Beta"], "least used first, unused still last")
    model.toggleSortDirection()

    // Time passes while the window is away: Alpha overtakes Gamma when returning to key.
    clock += 1_200
    panel.controller.windowDidBecomeKey()
    XCTAssertEqual(titles(model), ["Alpha", "Gamma", "Beta"], "returning to key commits elapsed time and re-sorts")

    let saved = try XCTUnwrap(panel.navigation.viewState)
    XCTAssertEqual(saved.installed.sort, "mostUsed")
    XCTAssertTrue(saved.installed.descending)
    let reopened = try makeController()
    defer { Task { await reopened.shutdown() } }
    reopened.navigation.viewState = saved
    XCTAssertEqual(reopened.controller.library.sort, .mostUsed)
    XCTAssertTrue(reopened.controller.library.descending)
  }

  func testAClearedSearchAndEachEmptyStateRecovers() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    XCTAssertEqual(model.emptyState, .loading, "nothing is known until the library has been read")
    XCTAssertNil(model.summary, "the grid says the library is being read; the bar under it does not say it again")
    try await installNames(panel, count: 3)
    XCTAssertNotNil(model.summary, "once read, the bar counts what the grid shows")
    model.setText("zzz")
    XCTAssertEqual(model.emptyState, .search(text: "zzz"))
    model.setText("https://steamcommunity.com/sharedfiles/filedetails/?id=3632513108")
    XCTAssertEqual(
      model.emptyState, .notInstalled(itemID: "3632513108"), "a link to an item not installed says so")
    model.clearSearch()
    model.setRequired("Customizable", true)
    XCTAssertEqual(model.emptyState, .filters(count: 1))
    model.setIncluded("Anime", false)
    XCTAssertEqual(model.emptyState, .filters(count: 2))
    model.clearFilters()
    XCTAssertNil(model.emptyState)
    panel.store.librarySnapshot.wallpapers = []
    XCTAssertEqual(model.emptyState, .emptyLibrary)
  }

  /// A Workshop id typed digit by digit is a search until it is complete: only an id pasted,
  /// confirmed with Return or restored says the item is not installed.
  func testATypedIdSaysItIsNotInstalledOnlyOnceItArrivedWhole() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 3)
    let id = "3632513108"
    var typed = ""
    for digit in id {
      typed.append(digit)
      model.setText(typed)
      XCTAssertEqual(model.emptyState, .search(text: typed), "a prefix being typed names no item")
    }
    model.submitSearch()
    XCTAssertEqual(model.emptyState, .notInstalled(itemID: id), "Return says the id is complete")
    model.setText(id + "9")
    XCTAssertEqual(model.emptyState, .search(text: id + "9"), "typing on makes it a prefix again")

    model.clearSearch()
    model.setText(id)
    XCTAssertEqual(model.emptyState, .notInstalled(itemID: id), "a pasted id is whole")
    model.flushViewState()
    // The model holds its controller unowned, so the controller is kept alive while asked.
    let reopened = panel.buildController()
    XCTAssertEqual(
      reopened.library.emptyState, .notInstalled(itemID: id), "and so is the one a window left")
  }

  func testSelectingAChipRequiresItsTagAndHidingItExcludesIt() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let genre = try XCTUnwrap(LibraryFilterCatalog.section(key: "genre"))
    XCTAssertEqual(model.chipSelection("Anime"), .plain)
    model.setChip("Anime", .required)
    XCTAssertEqual(model.filter.requiredTags, ["Anime"])
    XCTAssertEqual(model.chipSelection("Anime"), .required)
    model.setChip("Anime", .excluded)
    XCTAssertEqual(model.filter.requiredTags, [], "a tag is never both required and excluded")
    XCTAssertEqual(model.filter.excludedTags, ["Anime"])
    XCTAssertFalse(model.chipsAreAtDefaults(in: genre))
    model.resetChips(in: genre)
    XCTAssertTrue(model.chipsAreAtDefaults(in: genre))
    XCTAssertFalse(model.filter.hasFilters)
  }

  func testATenThousandWallpaperLibraryFiltersAsTheUserTypes() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    panel.store.librarySnapshot.wallpapers = (0..<10_000).map {
      BridgeWallpaperEntry(
        id: "id\($0)", title: "Wallpaper \(($0 * 7919) % 10_000)", kind: .video, supported: true,
        active: false, selected: false, previewPath: nil)
    }
    XCTAssertEqual(model.visibleRows.count, 10_000)
    let started = Date()
    for text in ["W", "Wa", "Wal", "Wall", "Wallp", "Wallpaper 9"] {
      model.setText(text)
      _ = model.visibleRows
    }
    XCTAssertLessThan(Date().timeIntervalSince(started), 3, "typing filters the sorted library, which is not sorted again")
    XCTAssertEqual(model.visibleRows.count, 1_111)
  }

  // MARK: Covers

  func testATileHasNoImageUntilItsCoverStampIsReadThenOnlyTheCover() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try panel.installLibrary([
      LibrarySpec("a", "A", preview: .picture(0.2)), LibrarySpec("b", "B", preview: .none),
    ])
    let first = model.visibleRows
    XCTAssertEqual(first[0].cover, .pending)
    XCTAssertNil(first[0].coverSource, "never the full-size preview while the stamp is being read")
    XCTAssertEqual(first[1].cover, .none, "a wallpaper with no preview has no image to wait for")
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    guard case .stamped = model.visibleRows[0].cover else { return XCTFail("the stamp arrived") }
    XCTAssertNotNil(model.visibleRows[0].coverSource)
  }

  func testARescanKeepsEveryCoverAndAReplacedPreviewChangesOnlyItsOwn() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try panel.installLibrary([
      LibrarySpec("a", "A", preview: .picture(0.1)), LibrarySpec("b", "B", preview: .picture(0.5)),
      LibrarySpec("c", "C", preview: .picture(0.8)),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    let covers = model.visibleRows.map(\.coverSource)
    XCTAssertFalse(covers.contains { $0 == nil })

    try await panel.loadLibrary()
    try await panel.settleLibrary()
    XCTAssertEqual(model.visibleRows.map(\.coverSource), covers, "a rescan that replaced nothing leaves every cover alone")

    // The preview of `b` is replaced by a picture of another size.
    try Self.picture(size: 300, hue: 0.9).write(
      to: panel.library.appendingPathComponent("b/preview.png"))
    try await panel.loadLibrary()
    try await panel.waitUntil(timeout: 10) { model.visibleRows[1].coverSource != covers[1] }
    XCTAssertEqual(model.visibleRows[0].coverSource, covers[0])
    XCTAssertEqual(model.visibleRows[2].coverSource, covers[2], "the others keep theirs")
  }

  /// A one-off picture of a given size, for replacing a preview.
  private static func picture(size: Int, hue: Double) -> Data { PanelFixture.picture(hue: hue, size: size) }

  // MARK: Selection and language

  func testTheSelectionSurvivesALanguageChangeARenameAndAnEqualLibraryHandedOverAgain() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    model.toggleChecked("w01")
    model.toggleChecked("w02")

    try panel.controller.appLanguage.set("ja")
    XCTAssertEqual(model.selectedIDs, ["w01", "w02"], "the language changes the words, not the selection")
    XCTAssertEqual(titles(model), ["w00", "w01", "w02", "w03"])

    panel.store.librarySnapshot.wallpapers = panel.store.librarySnapshot.wallpapers
    XCTAssertEqual(model.selectedIDs, ["w01", "w02"], "an equal library handed over again changes nothing")

    var renamed = panel.store.librarySnapshot.wallpapers
    renamed[1] = BridgeWallpaperEntry(
      id: "w01", title: "Zeta", kind: renamed[1].kind, supported: true, active: false,
      selected: false, previewPath: nil)
    panel.store.librarySnapshot.wallpapers = renamed
    XCTAssertEqual(titles(model).last, "Zeta", "the renamed wallpaper sorts by its new title")
    XCTAssertEqual(model.selectedIDs, ["w01", "w02"], "and is still ticked")
  }

  func testLeavingThePageClosesItsPopoverAndReportsWhatWaited() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.sleep = ManualSleeper().closure
    model.setText("abc")
    model.openImport(from: .page)
    model.leavePage()
    XCTAssertNil(model.importAnchor)
    XCTAssertFalse(panel.controller.shell.isPopoverOpen)
    XCTAssertEqual(panel.navigation.viewState?.installed.text, "abc")
  }

  // MARK: Selection

  func testTheSelectionOutlivesTheViewSearchAndFiltersAndABatchReachesHiddenMembers() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 6)
    model.toggleSelecting()
    for id in ["w01", "w02", "w03"] { model.toggleChecked(id) }
    XCTAssertEqual(model.selectedIDs, ["w01", "w02", "w03"])

    model.setText("zzz")
    model.setRequired("Customizable", true)
    model.show(.favorites)
    XCTAssertEqual(titles(model), [])
    XCTAssertEqual(model.selectedIDs, ["w01", "w02", "w03"], "what is hidden stays ticked")

    model.trashSelection()
    try await panel.waitUntil { !panel.dialogs.confirmations.isEmpty }
    XCTAssertEqual(
      panel.dialogs.confirmations.last?.title, L("Move 3 wallpapers to Trash?"),
      "the confirmation names the whole selection, hidden members included")

    model.clearFilters()
    model.clearSearch()
    model.show(.all)
    model.selectAllVisible()
    XCTAssertEqual(model.selectedIDs.count, 6, "Select all ticks what is on screen")
    model.setText("w01")
    model.clearSelection()
    model.selectAllVisible()
    XCTAssertEqual(model.selectedIDs, ["w01"], "and only that")
  }

  func testLeavingSelectionModeAndEscapePutTheSelectionAway() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    XCTAssertFalse(model.escape(), "nothing to leave: the key is not taken")
    model.toggleSelecting()
    model.toggleChecked("w00")
    model.toggleSelecting()
    XCTAssertTrue(model.selection.isEmpty, "leaving selection mode clears the selection")
    model.toggleSelecting()
    model.toggleChecked("w00")
    model.clearSelection()
    XCTAssertTrue(model.isSelecting, "Clear stays in selection mode")
    model.toggleChecked("w01")
    XCTAssertTrue(model.escape())
    XCTAssertTrue(model.selection.isEmpty)
    XCTAssertFalse(model.isSelecting, "Escape leaves selection mode too")
    model.beginNewCollection()
    XCTAssertNil(model.newCollectionName, "there is no selection to make a collection of")
  }

  func testToggleSelectingLeavesAndClearsMultiSelectStartedBySelectAllOrCommandClickInOneClick() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)

    XCTAssertFalse(model.hasActiveSelectionMode)
    model.selectAllVisible()
    XCTAssertFalse(model.isSelecting)
    XCTAssertEqual(model.selectedIDs.count, 4)
    XCTAssertTrue(model.hasActiveSelectionMode, "Select button shows Done after ⌘A")

    model.toggleSelecting()
    XCTAssertFalse(model.isSelecting)
    XCTAssertTrue(model.selection.isEmpty, "one click on Done clears the ⌘A selection")
    XCTAssertFalse(model.hasActiveSelectionMode)

    model.tileClicked("w02", clickCount: 1, modifiers: .command)
    XCTAssertEqual(model.selectedIDs, ["w02"])
    XCTAssertTrue(model.hasActiveSelectionMode, "Select button shows Done after ⌘-click")
    model.beginNewCollection()
    XCTAssertNotNil(model.newCollectionName)

    model.toggleSelecting()
    XCTAssertFalse(model.isSelecting)
    XCTAssertTrue(model.selection.isEmpty)
    XCTAssertNil(model.newCollectionName)
    XCTAssertFalse(model.hasActiveSelectionMode)
  }

  func testWallpapersThatLeaveTheLibraryLeaveTheSelection() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    model.toggleChecked("w00")
    model.toggleChecked("w02")
    panel.store.librarySnapshot.wallpapers.removeAll { $0.id == "w02" }
    XCTAssertEqual(model.selectedIDs, ["w00"], "a wallpaper that left is neither counted nor sent")
    model.pruneSelection()
    XCTAssertEqual(model.selection.ids, ["w00"])
    XCTAssertNil(model.selection.anchor.flatMap { $0 == "w02" ? $0 : nil })
  }

  func testShiftExtendsInTheOrderShownAndCommandTicks() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 6)
    model.tileClicked("w01", clickCount: 1, modifiers: .command)
    model.tileClicked("w04", clickCount: 1, modifiers: .shift)
    XCTAssertEqual(Set(model.selectedIDs), ["w01", "w02", "w03", "w04"])
    model.tileClicked("w02", clickCount: 1, modifiers: .command)
    XCTAssertEqual(Set(model.selectedIDs), ["w01", "w03", "w04"])
  }

  // MARK: Clicks

  func testAPlainClickChoosesTheDoubleClickAppliesAndTheCountComesFromTheClicksBefore() async throws {
    try await withApplyingPanel { panel, bridge, _ in
      let model = panel.controller.library
      var now = Date(timeIntervalSince1970: 1_000)
      model.clock = { now }
      model.doubleClickInterval = { 0.5 }
      try await panel.settleLibrary()

      model.tileClicked("c", modifiers: [])
      try await panel.waitUntil { panel.store.appSnapshot.selectedWallpaperId == "c" }
      XCTAssertTrue(bridge.applications.isEmpty, "a plain click applies nothing")
      XCTAssertTrue(model.selection.isEmpty)

      now.addTimeInterval(0.2)
      model.tileClicked("c", modifiers: [])
      try await panel.waitUntil { bridge.applications.contains { $0.1 == "c" } }
      let applied = bridge.applications.count

      now.addTimeInterval(0.1)
      model.tileClicked("c", modifiers: [])
      try await panel.quiet()
      XCTAssertEqual(bridge.applications.count, applied, "the third click starts over as a plain one")

      now.addTimeInterval(2)
      model.tileClicked("b", modifiers: [])
      now.addTimeInterval(0.1)
      model.tileClicked("a", modifiers: [])
      try await panel.quiet()
      XCTAssertFalse(bridge.applications.contains { $0.1 == "b" }, "two clicks on two tiles are not a double click")
    }
  }

  func testClicksInSelectionModeTickAndNeverChoose() async throws {
    try await withApplyingPanel { panel, _, _ in
      let model = panel.controller.library
      try await panel.settleLibrary()
      let before = panel.store.appSnapshot.selectedWallpaperId
      model.toggleSelecting()
      model.tileClicked("b", clickCount: 1, modifiers: [])
      XCTAssertEqual(model.selectedIDs, ["b"])
      try await panel.quiet()
      XCTAssertEqual(panel.store.appSnapshot.selectedWallpaperId, before, "the inspector is untouched")
    }
  }

  func testReturnOrSpaceOnAFocusedTileIsAClickAndAFavoriteIsToggledByItsHeart() async throws {
    try await withApplyingPanel { panel, _, _ in
      let model = panel.controller.library
      try await panel.settleLibrary()
      model.tileActivated("b")
      try await panel.waitUntil { panel.store.appSnapshot.selectedWallpaperId == "b" }
      await model.toggleFavorite("b").value
      XCTAssertEqual(panel.controller.favoriteIDs, ["b"])
      XCTAssertEqual(PanelPreferences.favorites(in: panel.defaults), ["b"], "written at once")
    }
  }

  // MARK: Delete

  func testDeleteTrashesTheSelectionWhetherOrNotTheFocusedTileIsInItElseTheFocusedTile() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    model.focusedID = "w03"
    XCTAssertTrue(model.deleteSelectionOrFocused())
    try await panel.waitUntil { panel.dialogs.confirmations.count == 1 }
    XCTAssertEqual(panel.dialogs.confirmations[0].title, L("Move w03 to Trash?"), "no selection: the focused tile")
    try await panel.quiet()

    model.toggleChecked("w00")
    model.toggleChecked("w01")
    XCTAssertTrue(model.deleteSelectionOrFocused())
    try await panel.waitUntil { panel.dialogs.confirmations.count == 2 }
    XCTAssertEqual(
      panel.dialogs.confirmations[1].title, L("Move 2 wallpapers to Trash?"),
      "a selection: all of it, though the focused tile is not in it")
  }

  func testDeleteDoesNothingWithNothingToDeleteOrWhileTheRendererIsBusy() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 2)
    XCTAssertFalse(model.deleteSelectionOrFocused(), "no selection and no focus: the key is not taken")
    model.focusedID = "w00"
    let gate = AsyncGate()
    let running = Task { @MainActor in await panel.store.commands.run { await gate.wait() } }
    try await panel.waitUntil { panel.store.commands.isBusy }
    XCTAssertFalse(model.canTrash)
    XCTAssertFalse(model.deleteSelectionOrFocused())
    XCTAssertNil(model.trashSelection())
    gate.open()
    _ = await running.value
    XCTAssertTrue(model.canTrash)
  }

  // MARK: Batch actions

  func testAddToPlaylistAppendsTheSelectionInTheOrderTickedToTheTargetDisplay() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    XCTAssertNil(model.addSelectionToPlaylist(), "nothing is ticked")
    model.toggleChecked("w02")
    model.toggleChecked("w00")
    XCTAssertTrue(model.canAddSelectionToPlaylist)
    await model.addSelectionToPlaylist()?.value
    XCTAssertEqual(panel.playlists.playlist(for: "primary").wallpaperIDs, ["w02", "w00"])
    XCTAssertEqual(model.selectedIDs, ["w02", "w00"], "the selection stays")
  }

  /// Adding says how many were added. A playlist that is off, or plays something other than its
  /// list, will not show them, so the notice says that too and offers the playlist's settings.
  func testAddToPlaylistSaysWhatItDidAndWhetherThePlaylistPlaysTheList() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    model.toggleChecked("w00")
    model.toggleChecked("w01")
    await model.addSelectionToPlaylist()?.value
    XCTAssertEqual(
      model.notice, L("Added \(2) wallpapers to this display’s list. Its playlist is not playing the list."))
    XCTAssertEqual(model.noticeLink, .playlistSettings, "a playlist that is off is one click from its settings")

    panel.playlists.update("primary") {
      $0.mode = .rotate
      $0.source = .list
    }
    model.toggleChecked("w02")
    await model.addSelectionToPlaylist()?.value
    XCTAssertEqual(model.notice, L("Added 1 wallpaper to this display’s list."))
    XCTAssertNil(model.noticeLink, "a playlist that rotates through its list needs no settings")
    await model.addSelectionToPlaylist()?.value
    XCTAssertEqual(model.notice, L("Already on this display’s list."))

    panel.playlists.update("primary") { $0.source = .all }
    await model.addSelectionToPlaylist()?.value
    XCTAssertEqual(model.noticeLink, .playlistSettings, "it plays the whole library, not the list")
  }

  func testAddToPlaylistNeedsADisplayThatCanHaveOne() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 2)
    model.toggleChecked("w00")
    panel.store.settingsSnapshot.displays[0].enabled = false
    XCTAssertFalse(model.canAddSelectionToPlaylist, "a disabled target has no playlist to add to")
    panel.store.settingsSnapshot.displays[0].enabled = true
    panel.store.settingsSnapshot.displays[0].mode = .mirror
    XCTAssertFalse(model.canAddSelectionToPlaylist, "neither has a mirror")
  }

  func testAddingToACollectionSaysHowManyAndLeavesTheSelection() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    let night = try panel.collections.create(name: "Night", wallpaperIDs: ["w03"])
    model.toggleChecked("w00")
    await model.addSelection(to: panel.controller.collectionRows[0])?.value
    XCTAssertEqual(panel.collections.collections[0].wallpaperIDs, ["w03", "w00"])
    XCTAssertEqual(model.notice, L("Added 1 wallpaper to “Night”."))
    model.toggleChecked("w01")
    await model.addSelection(to: panel.controller.collectionRows[0])?.value
    XCTAssertEqual(model.notice, L("Added 2 wallpapers to “Night”."))
    XCTAssertEqual(model.selectedIDs, ["w00", "w01"])
    _ = night
  }

  func testTheNoticeGoesAfterFiveSeconds() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    model.say("Done.")
    XCTAssertEqual(model.notice, "Done.")
    try await timerRequested(clock)
    XCTAssertEqual(clock.requested, [.seconds(5)])
    clock.fireNext()
    try await panel.waitUntil { model.notice == nil }
  }

  func testANewCollectionFromTheSelectionIsNamedInTheBarAndIsNotShown() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    model.toggleChecked("w01")
    model.toggleChecked("w03")
    model.beginNewCollection()
    XCTAssertEqual(model.newCollectionName, "")
    XCTAssertNil(model.createCollectionFromSelection(), "a blank name does nothing, and the field stays")
    XCTAssertEqual(model.newCollectionName, "")
    model.setNewCollectionName("  Favorites of May  ")
    await model.createCollectionFromSelection()?.value
    XCTAssertEqual(panel.collections.collections.map(\.name), ["Favorites of May"])
    XCTAssertEqual(panel.collections.collections[0].wallpaperIDs, ["w01", "w03"])
    XCTAssertNil(model.newCollectionName, "the field closes once the collection exists")
    XCTAssertEqual(model.notice, L("Added 2 wallpapers to “Favorites of May”."))
    XCTAssertEqual(model.scope, .all, "a collection made from the selection is not switched to")
    model.beginNewCollection()
    model.cancelNewCollection()
    XCTAssertNil(model.newCollectionName)
  }

  func testAnInvalidCollectionNameGoesToTheBannerAndKeepsTheField() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 2)
    model.toggleChecked("w00")
    model.beginNewCollection()
    // A pasted line break is the refusal a single-line field can still be handed.
    model.setNewCollectionName("Night\nDay")
    await model.createCollectionFromSelection()?.value
    XCTAssertNotNil(panel.controller.errors.message)
    XCTAssertEqual(model.newCollectionName, "Night\nDay", "the person can correct the name")
    XCTAssertTrue(panel.collections.collections.isEmpty)
  }

  func testTheBarsCollectionNameStopsAtTheLongestNameTheStoreTakes() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 2)
    model.toggleChecked("w00")
    model.beginNewCollection()
    model.setNewCollectionName(String(repeating: "n", count: 200))
    XCTAssertEqual(model.newCollectionName?.count, 128)
    await model.createCollectionFromSelection()?.value
    XCTAssertEqual(panel.collections.collections.map(\.name.count), [128], "so it is never refused")
  }

  func testTheWindowHasOneCollectionNameFieldAtATime() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let editor = panel.controller.shell.collectionEditor
    try await installNames(panel, count: 2)
    let night = try panel.collections.create(name: "Night", wallpaperIDs: [])
    model.toggleChecked("w00")

    editor.beginCreate()
    model.beginNewCollection()
    XCTAssertFalse(editor.isOpen, "the bar's field closes the sidebar's")
    XCTAssertEqual(model.newCollectionName, "")

    editor.beginRename(night.id)
    XCTAssertNil(model.newCollectionName, "a sidebar rename closes the bar's field")
    model.beginNewCollection()
    editor.beginCreate()
    XCTAssertNil(model.newCollectionName, "and so does the sidebar's +")
    XCTAssertTrue(editor.isOpen)
  }

  func testTheBarsCollectionToolsWaitForASidebarRenameOrDelete() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 2)
    let night = try panel.collections.create(name: "Night", wallpaperIDs: ["w00"])
    model.show(.collection(night.id))
    model.toggleChecked("w00")
    XCTAssertFalse(model.isChangingCollection)
    XCTAssertTrue(model.canRemoveSelectionFromCollection)

    // The sidebar's rename and delete run under the collection editor's keys; while one is in
    // flight (a delete waits on its confirmation sheet), the bar's tools wait too.
    for key in [CollectionEditorModel.renameKey, CollectionEditorModel.deleteKey] {
      let gate = ManualSleeper()
      let change = panel.controller.launch(key) { try await gate.sleep(.seconds(1)) }
      await gate.waitUntilPending()
      XCTAssertTrue(model.isChangingCollection, key)
      XCTAssertFalse(model.canRemoveSelectionFromCollection, key)
      gate.fireAll()
      await change.value
      XCTAssertFalse(model.isChangingCollection, key)
    }
  }

  func testRemovingFromTheShownCollectionNeedsAMemberAndSaysHowMany() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 4)
    let night = try panel.collections.create(name: "Night", wallpaperIDs: ["w00", "w01"])
    XCTAssertFalse(model.canRemoveSelectionFromCollection, "no collection is shown")
    model.show(.collection(night.id))
    model.toggleChecked("w03")
    XCTAssertFalse(model.canRemoveSelectionFromCollection, "none of the ticked is a member")
    model.toggleChecked("w00")
    model.toggleChecked("w01")
    XCTAssertTrue(model.canRemoveSelectionFromCollection)
    await model.removeSelectionFromShownCollection()?.value
    XCTAssertEqual(panel.collections.collections[0].wallpaperIDs, [])
    XCTAssertEqual(model.notice, L("Removed 3 wallpapers from “Night”."))
  }

  // MARK: The sweep, as the model drives it

  private func measure(_ model: InstalledBrowserModel) {
    model.geometry.viewport = CGSize(width: 760, height: 500)
    model.geometry.cellSize = CGSize(width: 165, height: 200)
    model.geometry.contentHeight = 1_000
  }

  /// A point in the middle of the tile at `index`, in the scroll view's coordinates.
  private func point(_ model: InstalledBrowserModel, _ index: Int) -> CGPoint {
    let frame = model.geometry.frame(ofIndex: index)
    return CGPoint(x: frame.midX, y: frame.midY)
  }

  func testHoldingAPressTicksItsTileSweepingExtendsTheRunAndTheClickThatEndsItChangesNothing() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await installNames(panel, count: 8)
    measure(model)
    XCTAssertFalse(panel.controller.dragSelectLearned)

    model.sweepPressed(at: point(model, 0), modifiers: [])
    XCTAssertEqual(model.armingID, "w00", "the pressed tile shows the hold in progress")
    try await timerRequested(clock)
    XCTAssertEqual(clock.requested, [.milliseconds(350)])
    clock.fireNext()
    try await panel.waitUntil { model.selection.ids == ["w00"] }
    XCTAssertNil(model.armingID)

    model.sweepMoved(to: point(model, 3))
    XCTAssertEqual(Set(model.selectedIDs), ["w00", "w01", "w02", "w03"])
    model.sweepMoved(to: point(model, 1))
    XCTAssertEqual(Set(model.selectedIDs), ["w00", "w01"], "sweeping back gives the overshoot back")

    model.endSweep()
    XCTAssertTrue(panel.controller.dragSelectLearned, "covering two tiles teaches the gesture")
    XCTAssertTrue(PanelPreferences.dragSelectLearned(in: panel.defaults), "and it is remembered")
    model.tileClicked("w01", clickCount: 1, modifiers: [])
    XCTAssertEqual(Set(model.selectedIDs), ["w00", "w01"], "the click ending the press does not toggle")
    XCTAssertEqual(panel.store.appSnapshot.selectedWallpaperId, nil, "and does not choose")
    try await panel.waitUntil { !model.swallowsClick }
    model.tileClicked("w01", clickCount: 1, modifiers: .command)
    XCTAssertEqual(model.selectedIDs, ["w00"], "the next click counts again")
  }

  func testAQuickDragOutsideASelectionACommandPressAndAPressOnAHeartStartNoSweep() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await installNames(panel, count: 8)
    measure(model)

    model.sweepPressed(at: point(model, 0), modifiers: [])
    model.sweepMoved(to: point(model, 3))
    XCTAssertNil(model.sweep, "an ordinary drag is left alone")
    XCTAssertTrue(model.selection.isEmpty)
    XCTAssertNil(model.holdTask, "the hold was given up")

    model.sweepPressed(at: point(model, 0), modifiers: .command)
    XCTAssertNil(model.sweep)
    model.sweepPressed(at: point(model, 0), modifiers: .shift)
    XCTAssertNil(model.sweep)

    let frame = model.geometry.frame(ofIndex: 2)
    model.sweepPressed(at: CGPoint(x: frame.maxX - 10, y: frame.minY + 10), modifiers: [])
    XCTAssertNil(model.sweep, "a press on the heart is a click on the heart")
    model.sweepPressed(at: CGPoint(x: 5, y: 5), modifiers: [])
    XCTAssertNil(model.sweep, "off any tile")
  }

  func testWithASelectionUnderWayMovingOntoAnotherTileSweepsWithoutAHold() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.sleep = ManualSleeper().closure
    try await installNames(panel, count: 8)
    measure(model)
    model.toggleChecked("w00")

    model.sweepPressed(at: point(model, 1), modifiers: [])
    XCTAssertEqual(model.sweep?.isEager, true)
    model.sweepMoved(to: point(model, 3))
    XCTAssertEqual(Set(model.selectedIDs), ["w00", "w01", "w02", "w03"])
    model.endSweep()
  }

  func testPressingTheCheckOfATileStartsAnEagerSweepEvenWithNothingTicked() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    model.sleep = ManualSleeper().closure
    try await installNames(panel, count: 8)
    measure(model)
    let frame = model.geometry.frame(ofIndex: 0)
    model.sweepPressed(at: CGPoint(x: frame.minX + 12, y: frame.minY + 12), modifiers: [])
    XCTAssertEqual(model.sweep?.isEager, true)
    model.endSweep()
  }

  func testACheckHeldLongEnoughToSweepIsNotToggledAgainByItsOwnClick() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await installNames(panel, count: 4)
    measure(model)
    let frame = model.geometry.frame(ofIndex: 0)
    model.sweepPressed(at: CGPoint(x: frame.minX + 12, y: frame.minY + 12), modifiers: [])
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil { model.selection.ids == ["w00"] }
    model.endSweep()
    model.toggleChecked("w00")
    XCTAssertEqual(model.selectedIDs, ["w00"], "the click ending the press changes nothing")
  }

  func testTheGridScrollsUnderAPointerAtItsEdgeAndTheTileThatArrivesJoinsTheSweep() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await installNames(panel, count: 24)
    measure(model)
    model.geometry.contentHeight = 1_600
    var scrolled: [CGFloat] = []
    model.scrollGrid = { scrolled.append($0) }
    model.toggleChecked("w00")

    model.sweepPressed(at: point(model, 1), modifiers: [])
    model.sweepMoved(to: point(model, 2))
    // The pointer rests in the bottom band, over the tile at column 2 of the row there.
    let resting = CGPoint(x: point(model, 2).x, y: 490)
    model.sweepMoved(to: resting)
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil { !scrolled.isEmpty }
    XCTAssertGreaterThan(scrolled[0], 0, "down, by a third of how deep into the band the pointer is")
    XCTAssertEqual(model.geometry.offsetY, scrolled[0])
    XCTAssertGreaterThan(model.selection.count, 3, "tiles that scrolled under the pointer joined the run")
    model.endSweep()
    XCTAssertNil(model.autoscrollTask)
    let count = scrolled.count
    clock.fireAll()
    try await panel.quiet()
    XCTAssertEqual(scrolled.count, count, "nothing scrolls once the press is over")
  }

  // MARK: The animated previews

  func testScrollingPreviewChangesOnlyInvalidateTheAffectedTile() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let changed = PreviewChangeFlag()
    withObservationTracking {
      _ = model.playingAnimation(for: "visible")
    } onChange: { changed.set() }

    model.gridAnimations["entering"] = Data([1])
    model.gridAnimations["entering"] = nil
    XCTAssertFalse(changed.isSet, "another preview entering or leaving must not redraw this tile")
    model.gridAnimations["visible"] = Data([2])
    XCTAssertTrue(changed.isSet, "the tile must redraw when its own preview arrives")

    let released = PreviewChangeFlag()
    withObservationTracking {
      _ = model.playingAnimation(for: "visible")
    } onChange: { released.set() }
    model.releaseGridPreviews()
    XCTAssertTrue(released.isSet, "releasing previews must notify the tiles that were playing")
    XCTAssertNil(model.playingAnimation(for: "visible"))
  }

  private final class PreviewChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }

  /// Turns on Settings › General › Play Library previews only on hover.
  private func playOnHover(_ panel: PanelFixture) async throws {
    try await panel.controller.setLibraryPreviewsOnHover(true)
    XCTAssertTrue(panel.controller.library.playsPreviewsOnHover)
  }

  private func playing(_ model: InstalledBrowserModel, _ ids: String...) -> Bool {
    ids.allSatisfy { model.playingAnimation(for: $0) != nil }
  }

  func testEveryAnimatedTileOnScreenPlaysWithoutAPointerAndOnlyWhileOnScreen() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try panel.installLibrary([
      LibrarySpec("gif1", "Aurora", preview: .animation),
      LibrarySpec("gif2", "Breeze", preview: .animation),
      LibrarySpec("gif3", "Cinder", preview: .animation),
      LibrarySpec("png", "Dune", preview: .picture(0.3)),
      LibrarySpec("none", "Ember", preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    XCTAssertFalse(model.playsPreviewsOnHover, "every tile plays unless hover is turned on")

    for id in ["gif1", "gif2", "png", "none"] { model.tileVisibilityChanged(id, isOnScreen: true) }
    try await wait(panel, "both animations on screen") { playing(model, "gif1", "gif2") }
    XCTAssertNil(model.playingAnimation(for: "gif3"), "a tile off screen loads nothing")
    XCTAssertNil(model.playingAnimation(for: "png"), "a picture has nothing to animate")
    XCTAssertNil(model.playingAnimation(for: "none"))
    XCTAssertNil(model.livePreview, "no pointer is needed")

    model.tileVisibilityChanged("gif1", isOnScreen: false)
    XCTAssertNil(model.playingAnimation(for: "gif1"), "scrolling away releases it at once")
    model.tileVisibilityChanged("gif3", isOnScreen: true)
    try await wait(panel, "the tile scrolled in") { playing(model, "gif2", "gif3") }

    model.setGridHidden(true)
    XCTAssertTrue(model.gridAnimations.isEmpty, "a hidden window plays nothing")
    model.setGridHidden(false)
    try await wait(panel, "the same tiles once shown") { playing(model, "gif2", "gif3") }
    model.windowWentAway()
    XCTAssertTrue(playing(model, "gif2", "gif3"), "a window that is only not key keeps playing")

    model.setText("Breeze")
    model.releaseLivePreviewIfHidden()
    XCTAssertNil(model.playingAnimation(for: "gif3"), "a tile filtered away stops playing")
    XCTAssertTrue(playing(model, "gif2"))

    model.leavePage()
    XCTAssertTrue(model.gridAnimations.isEmpty, "leaving the page releases every animation")
  }

  func testTurningHoverOnStopsTheGridAndTurningItOffPlaysTheTilesOnScreenAgain() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try panel.installLibrary([
      LibrarySpec("gif1", "A", preview: .animation), LibrarySpec("gif2", "B", preview: .animation),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    model.tileVisibilityChanged("gif1", isOnScreen: true)
    model.tileVisibilityChanged("gif2", isOnScreen: true)
    try await wait(panel, "both animations") { playing(model, "gif1", "gif2") }

    try await playOnHover(panel)
    XCTAssertTrue(model.gridAnimations.isEmpty, "only the hovered tile plays now")
    XCTAssertNil(model.playingAnimation(for: "gif1"))
    model.pointerEntered("gif1")
    try await timerRequested(clock)
    clock.fireNext()
    try await wait(panel, "the hovered tile") { model.livePreview?.id == "gif1" }
    XCTAssertTrue(playing(model, "gif1"))
    XCTAssertNil(model.playingAnimation(for: "gif2"))

    try await panel.controller.setLibraryPreviewsOnHover(false)
    XCTAssertNil(model.livePreview, "the hovered tile gives way to the grid")
    try await wait(panel, "the tiles still on screen, without being reported again") {
      playing(model, "gif1", "gif2")
    }
  }

  func testOnHoverTheOneTilePlayingIsTheOneThePointerRestedOnAndNothingElseAnimates() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await playOnHover(panel)
    try panel.installLibrary([
      LibrarySpec("gif1", "Moving", preview: .animation),
      LibrarySpec("gif2", "Moving too", preview: .animation),
      LibrarySpec("png", "Still", preview: .picture(0.3)),
      LibrarySpec("none", "Nothing", preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    XCTAssertNil(model.livePreview, "no tile animates at rest")

    model.pointerEntered("gif1")
    XCTAssertNil(model.livePreview, "the pointer must settle before anything loads")
    try await timerRequested(clock)
    XCTAssertEqual(clock.requested, [.milliseconds(160)])
    clock.fireNext()
    try await panel.waitUntil(timeout: 10) { model.livePreview?.id == "gif1" }

    model.pointerLeft("gif1")
    XCTAssertNil(model.livePreview, "leaving releases it at once")
    model.pointerEntered("gif2")
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil(timeout: 10) { model.livePreview?.id == "gif2" }
    model.pointerEntered("gif1")
    XCTAssertNil(model.livePreview, "moving to another tile releases the first, never two at once")

    model.pointerEntered("png")
    clock.fireAll()
    try await panel.quiet()
    XCTAssertNil(model.livePreview, "a picture has nothing to animate")
    model.pointerEntered("none")
    try await panel.quiet()
    XCTAssertNil(model.livePreview)
  }

  func testSweepingAcrossTilesWithoutStoppingAHeldButtonAndAClickFocusPlayNothing() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await playOnHover(panel)
    try panel.installLibrary([
      LibrarySpec("gif1", "A", preview: .animation), LibrarySpec("gif2", "B", preview: .animation),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()

    model.pointerEntered("gif1")
    model.pointerEntered("gif2")
    model.pointerLeft("gif2")
    clock.fireAll()
    try await panel.quiet()
    XCTAssertNil(model.livePreview, "the pointer never rested")
    XCTAssertGreaterThanOrEqual(clock.cancelledCount, 2, "each change cancelled the pending dwell")

    model.focusChanged("gif1", isFocused: true, byKeyboard: false)
    clock.fireAll()
    try await panel.quiet()
    XCTAssertNil(model.livePreview, "a focus that is not keyboard focus starts nothing")
  }

  func testKeyboardFocusPlaysATileThePointerTakesOverAndGivesBackAndEverythingReleases() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await playOnHover(panel)
    try panel.installLibrary([
      LibrarySpec("gif1", "A", preview: .animation), LibrarySpec("gif2", "B", preview: .animation),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()

    model.focusChanged("gif1", isFocused: true, byKeyboard: true)
    XCTAssertEqual(model.focusedID, "gif1", "the focused tile is what Delete acts on")
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil(timeout: 10) { model.livePreview?.id == "gif1" }

    model.pointerEntered("gif2")
    XCTAssertNil(model.livePreview, "the pointer takes over from focus")
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil(timeout: 10) { model.livePreview?.id == "gif2" }
    model.pointerLeft("gif2")
    try await timerRequested(clock)
    clock.fireNext()
    try await panel.waitUntil(timeout: 10) { model.livePreview?.id == "gif1" }

    model.windowWentAway()
    XCTAssertNil(model.livePreview, "a window that lost focus or was hidden plays nothing")
    model.focusChanged("gif1", isFocused: false, byKeyboard: true)
    XCTAssertNil(model.focusedID)
  }

  func testATileFilteredAwayStopsPlayingAndASweepHoldsEverythingStill() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    let clock = ManualSleeper()
    model.sleep = clock.closure
    model.isMouseButtonDown = { false }
    try await playOnHover(panel)
    try panel.installLibrary([
      LibrarySpec("gif1", "Moving", preview: .animation), LibrarySpec("other", "Other", preview: .none),
    ])
    try await panel.loadLibrary()
    try await panel.settleLibrary()
    measure(model)

    model.pointerEntered("gif1")
    try await timerRequested(clock)
    clock.fireNext()
    try await wait(panel, "the first animation") { model.livePreview != nil }
    model.setText("other")
    model.releaseLivePreviewIfHidden()
    XCTAssertNil(model.livePreview, "the tile left the list")

    model.setText("")
    model.pointerLeft("gif1")
    model.pointerEntered("gif1")
    model.sweepPressed(at: point(model, 0), modifiers: [])
    clock.fireAll()
    try await panel.quiet()
    XCTAssertNil(model.livePreview, "nothing plays while a sweep is under way")
    model.endSweep()
    // The report of the search text waits on the same clock; every timer is let go until the
    // dwell has been.
    try await wait(panel, "the animation after the sweep") {
      clock.fireAll()
      return model.livePreview?.id == "gif1"
    }
  }

  // MARK: Import

  func testTheImportPopoverStartsAtSkipAndOpensFromOneAnchorAtATime() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    XCTAssertEqual(model.importDuplicates, .skip, "keep what the library holds")
    panel.controller.shell.setFiltersShown(true)
    XCTAssertFalse(panel.controller.shell.isPopoverOpen, "the Filters sidebar is not a popover")
    model.openImport(from: .page)
    XCTAssertTrue(panel.controller.shell.areFiltersShown, "and stays open beside it")
    XCTAssertEqual(model.importAnchor, .page)
    XCTAssertTrue(panel.controller.shell.isPopoverOpen)
    model.toggleImport(from: .page)
    XCTAssertNil(model.importAnchor)
    XCTAssertFalse(panel.controller.shell.isPopoverOpen)
    model.openImport(from: .page)
    model.openImport(from: .pill)
    XCTAssertEqual(model.importAnchor, .pill, "the popover moves to the anchor that asked last")
    model.closeImport()
    XCTAssertNil(model.importAnchor)
  }

  func testAFinishedImportShowsInThePillUntilItsPopoverHasBeenOpenedAndClosed() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let controller = panel.controller
    let model = controller.library
    XCTAssertFalse(ImportActivityPill.isActive(in: controller), "an idle app has no pill")
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
      defer: true)
    window.isReleasedWhenClosed = false
    panel.dialogs.presentingWindow = window
    let source = panel.root.appendingPathComponent("sources/123456")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("movie".utf8).write(to: source.appendingPathComponent("movie.mp4"))
    try JSONSerialization.data(withJSONObject: ["title": "T", "type": "video", "file": "movie.mp4"])
      .write(to: source.appendingPathComponent("project.json"))
    controller.chooseImportFiles = { _, _ in [source] }

    await model.chooseImportFiles().value
    try await panel.waitUntil(timeout: 10) { controller.importState.report != nil && !controller.imports.isBusy }
    try await panel.waitUntil {
      model.importPill.state.report != nil && !model.importPill.state.isBusy
    }
    XCTAssertTrue(ImportActivityPill.isActive(in: controller))
    XCTAssertEqual(model.importPill.label, L("1 imported · 0 skipped"))

    model.openImport(from: .pill)
    XCTAssertTrue(ImportActivityPill.isActive(in: controller), "the popover keeps its anchor while it is open")
    model.closeImport()
    XCTAssertFalse(ImportActivityPill.isActive(in: controller), "it has been looked at")
  }

  /// Files and folders dropped on the page import as the picker's would, with no window to ask
  /// in; a drop that holds no file is not taken.
  func testFilesDroppedOnTheLibraryAreImportedAndADropWithoutFilesIsNotTaken() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let controller = panel.controller
    let model = controller.library
    XCTAssertNil(model.importDropped([try XCTUnwrap(URL(string: "https://example.com/wallpaper"))]))
    XCTAssertNil(model.importDropped([]))

    let source = panel.root.appendingPathComponent("dropped/123456")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("movie".utf8).write(to: source.appendingPathComponent("movie.mp4"))
    try JSONSerialization.data(withJSONObject: ["title": "T", "type": "video", "file": "movie.mp4"])
      .write(to: source.appendingPathComponent("project.json"))

    await model.importDropped([source])?.value
    try await panel.waitUntil(timeout: 10) { controller.importState.report != nil && !controller.imports.isBusy }
    XCTAssertEqual(controller.importState.report?.failures.count, 0)
    try await panel.waitUntil {
      model.importPill.state.report != nil && !model.importPill.state.isBusy
    }
    XCTAssertEqual(model.importPill.label, L("1 imported · 0 skipped"))
  }

  /// The favorite tool makes the ticked wallpapers favorites, and takes them all out when every
  /// one of them already is. The selection stays.
  func testTheFavoriteToolFavoritesTheSelectionAndTakesAFullyFavoritedOneOut() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let controller = panel.controller
    let model = controller.library
    try await installNames(panel, count: 4)
    XCTAssertNil(model.favoriteSelection(), "nothing is ticked")
    try await controller.toggleFavorite("w00")
    model.toggleChecked("w00")
    model.toggleChecked("w01")
    XCTAssertFalse(model.selectionIsAllFavorites, "one of the two is not a favorite yet")

    await model.favoriteSelection()?.value
    XCTAssertEqual(controller.favoriteIDs, ["w00", "w01"])
    XCTAssertEqual(PanelPreferences.favorites(in: panel.defaults), ["w00", "w01"])
    XCTAssertTrue(model.selectionIsAllFavorites)

    await model.favoriteSelection()?.value
    XCTAssertTrue(controller.favoriteIDs.isEmpty, "all favorites: the tool takes them out")
    XCTAssertTrue(PanelPreferences.favorites(in: panel.defaults).isEmpty)
    XCTAssertEqual(model.selectedIDs, ["w00", "w01"], "the selection stays")
  }

  func testAReportThatArrivesWhileThePopoverIsOpenNeedsNoPill() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let controller = panel.controller
    let model = controller.library
    panel.dialogs.presentingWindow = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
      defer: true)
    panel.dialogs.presentingWindow?.isReleasedWhenClosed = false
    let missing = panel.root.appendingPathComponent("not-there")
    controller.chooseImportFiles = { _, _ in [missing] }
    model.openImport(from: .page)
    await model.chooseImportFiles().value
    try await panel.waitUntil(timeout: 10) { controller.importState.report != nil && !controller.imports.isBusy }
    try await panel.quiet()
    XCTAssertFalse(ImportActivityPill.isActive(in: controller), "the report is already being read")
    XCTAssertEqual(model.importPill.state.report?.needsAttention, true)
    XCTAssertEqual(model.importPill.state.report?.failures.count, 1)
  }

  /// Clicking an inspector tag toggles it as a required filter; Option-clicking toggles it as
  /// excluded, canonicalizing catalog tags and keeping custom manifest tags verbatim.
  func testToggleTagFromInspectorTogglesRequiredAndExcludedAndCanonicalizesCatalogTags() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library

    model.toggleTagFromInspector("anime", exclude: false)
    XCTAssertEqual(model.filter.requiredTags, ["Anime"])
    XCTAssertEqual(model.chipSelection("Anime"), .required)

    model.toggleTagFromInspector("Anime", exclude: false)
    XCTAssertTrue(model.filter.requiredTags.isEmpty, "a second click clears the required tag")

    model.toggleTagFromInspector("Anime", exclude: true)
    XCTAssertEqual(model.filter.excludedTags, ["Anime"])
    XCTAssertEqual(model.chipSelection("anime"), .excluded)

    model.toggleTagFromInspector("Anime", exclude: false)
    XCTAssertEqual(model.filter.requiredTags, ["Anime"], "requiring removes the exclusion")
    XCTAssertTrue(model.filter.excludedTags.isEmpty)

    model.toggleTagFromInspector("Neon City", exclude: false)
    XCTAssertEqual(model.filter.requiredTags, ["Anime", "Neon City"], "custom tags stay verbatim")
    model.toggleTagFromInspector("   ", exclude: false)
    XCTAssertEqual(model.filter.requiredTags, ["Anime", "Neon City"], "blank tags are ignored")
  }

  /// Active filter chips stay aligned with narrowingFilterCount: view scopes (Favorites and a
  /// collection) stay in the scope bar, removing a chip removes its filter, and clearing narrowing
  /// filters keeps the active scope and search text intact.
  func testActiveFilterChipsAlignWithNarrowingFilterCountAndPreserveScopeOnClear() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let controller = panel.controller
    let model = controller.library
    try await installNames(panel, count: 3)

    let collection = try await controller.createCollection(name: "Night", wallpaperIDs: ["w00"])
    model.setText("w0")

    // Favorites as the active view scope is not a narrowing chip.
    model.setRequired(LibraryFilterCatalog.favoriteTag, true)
    XCTAssertEqual(model.narrowingFilterCount, 0)
    XCTAssertTrue(model.activeFilterChips.isEmpty)

    // Narrowing tags appear as removable chips while Favorites stays as the scope.
    model.setRequired("Anime", true)
    model.setIncluded("Web", false)
    XCTAssertEqual(model.narrowingFilterCount, 2)
    XCTAssertEqual(model.activeFilterChips.map(\.id), ["req-Anime", "exc-Web"])
    XCTAssertEqual(model.activeFilterChips.map(\.tone), [.included, .excluded])

    model.activeFilterChips[0].onRemove()
    XCTAssertEqual(model.filter.requiredTags, [LibraryFilterCatalog.favoriteTag])
    XCTAssertEqual(model.activeFilterChips.map(\.id), ["exc-Web"])

    model.setRequired("Approved", true)
    model.clearNarrowingFilters()
    XCTAssertEqual(model.narrowingFilterCount, 0)
    XCTAssertTrue(model.activeFilterChips.isEmpty)
    XCTAssertEqual(model.filter.requiredTags, [LibraryFilterCatalog.favoriteTag], "Favorites scope stays")
    XCTAssertEqual(model.filter.text, "w0", "search text stays")

    // Inside a collection scope, Favorites narrows that collection so it becomes a chip, while the
    // collection scope itself does not; clearing narrowing filters keeps the collection.
    model.show(.collection(collection.id))
    model.setRequired(LibraryFilterCatalog.favoriteTag, true)
    model.setIncluded("Scene", false)
    XCTAssertEqual(model.narrowingFilterCount, 2)
    XCTAssertEqual(model.activeFilterChips.map(\.id), ["req-\(LibraryFilterCatalog.favoriteTag)", "exc-Scene"])

    model.clearNarrowingFilters()
    XCTAssertEqual(model.filter.collectionID, collection.id, "collection scope stays")
    XCTAssertTrue(model.filter.requiredTags.isEmpty)
    XCTAssertTrue(model.filter.excludedTags.isEmpty)
    XCTAssertEqual(model.filter.text, "w0")
  }

  /// Creating a collection from the scope bar or a context menu opens the Filters sidebar with the
  /// Collections section expanded and starts the inline name editor.
  func testBeginCreatingCollectionInSidebarOpensSidebarCollectionsAndEditor() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let controller = panel.controller
    let model = controller.library
    controller.shell.setFiltersShown(false)
    model.openFilterGroups.remove("collections")

    model.beginCreatingCollectionInSidebar()
    XCTAssertTrue(controller.shell.areFiltersShown)
    XCTAssertTrue(model.openFilterGroups.contains("collections"))
    XCTAssertEqual(controller.shell.collectionEditor.mode, .create)
  }

  /// Keyboard Shift+Arrow range selection extends, shrinks and reverses around a stable anchor and
  /// preserves unrelated earlier ticks until a non-range action resets the gesture.
  func testExtendSelectionByKeyboardExtendsContractsReversesAndPreservesBaseTicks() async throws {
    let panel = try makeController()
    defer { Task { await panel.shutdown() } }
    let model = panel.controller.library
    try await installNames(panel, count: 6)

    // Pre-existing tick outside the new keyboard range stays when Shift+Arrow starts from w02.
    model.toggleChecked("w05")

    model.extendSelectionByKeyboard(from: "w02", to: "w03")
    XCTAssertEqual(model.selectedIDs, ["w05", "w02", "w03"])
    XCTAssertEqual(model.selection.anchor, "w02")

    model.extendSelectionByKeyboard(from: "w03", to: "w04")
    XCTAssertEqual(model.selectedIDs, ["w05", "w02", "w03", "w04"])

    model.extendSelectionByKeyboard(from: "w04", to: "w03")
    XCTAssertEqual(model.selectedIDs, ["w05", "w02", "w03"], "stepping back shrinks the range")

    model.extendSelectionByKeyboard(from: "w03", to: "w01")
    XCTAssertEqual(model.selectedIDs, ["w05", "w01", "w02"], "reversing past the anchor keeps it fixed")

    model.endKeyboardRange()
    XCTAssertEqual(model.selectedIDs, ["w05", "w01", "w02"], "ending the gesture leaves ticks intact")
  }
}
