import Carbon.HIToolbox
import XCTest
@testable import WallpaperMachine

/// The wallpaper carousel's choices and geometry: which wallpapers a scope holds, where the focus
/// goes, what a key and a scroll mean, which display it opens over and where each card sits.
final class WallpaperCarouselModelTests: XCTestCase {
    typealias Model = WallpaperCarouselModel

    private func wallpapers(_ ids: [String], favorites: Set<String> = []) -> [Model.Wallpaper] {
        ids.map { .init(id: $0, title: "Wallpaper \($0)", previewFile: nil, isFavorite: favorites.contains($0)) }
    }

    private func input(
        _ ids: [String], favorites: Set<String> = [], collections: [Model.Collection] = [], shown: String? = nil
    ) -> Model.Input {
        .init(displayID: "primary", shownWallpaperID: shown, library: wallpapers(ids, favorites: favorites),
              collections: collections)
    }

    // MARK: Scopes

    @MainActor
    func testLibraryRulesNarrowAndOrderTheCardsWithinEachScope() {
        let rows = [
            LibraryRows.row("a", size: 100, tags: ["Nature"]),
            LibraryRows.row("b", kind: .scene, size: 200, tags: ["Nature"]),
            LibraryRows.row("c", size: 300, tags: ["Nature"]),
            LibraryRows.row("d", size: 400, tags: ["Music"]),
        ]
        let fixture = input(["a", "b", "c", "d"], favorites: ["b", "d"], collections: [
            .init(id: "saved", name: "Saved", wallpaperIDs: ["a", "c", "d"]),
        ])
        let browsing = Model.Browsing(sort: .size, descending: true,
                                      filter: .init(requiredTags: ["Nature"], excludedTags: ["Scene"]))
        let order = browsing.orderedIDs(in: rows, favorites: ["b", "d"], lastUsed: [:], usage: [:], locale: .current)
        XCTAssertEqual(Model.items(fixture, scope: .all, orderedMatches: order).map(\.id), ["c", "a"])
        XCTAssertEqual(Model.items(fixture, scope: .collection("saved"), orderedMatches: order).map(\.id), ["c", "a"])
        XCTAssertTrue(Model.items(fixture, scope: .favorites, orderedMatches: order).isEmpty)
        XCTAssertTrue(Model.scopes(fixture).contains(.favorites), "filters must not silently drop the chosen scope")
        XCTAssertTrue(browsing.needsMetrics)
        XCTAssertFalse(Model.Browsing(sort: .lastUsed, filter: .init(excludedTags: ["Web"])).needsMetrics)
    }

    func testScopesOfferOnlyWhatHasSomethingToShow() {
        let none = input(["a", "b"])
        XCTAssertEqual(Model.scopes(none), [.all], "no favorites and no collections: nothing to choose between")

        let some = input(["a", "b", "c"], favorites: ["b"], collections: [
            .init(id: "nature", name: "Nature", wallpaperIDs: ["c", "gone"]),
            .init(id: "empty", name: "Empty", wallpaperIDs: []),
            .init(id: "left", name: "Left the library", wallpaperIDs: ["gone"]),
        ])
        XCTAssertEqual(Model.scopes(some), [.all, .favorites, .collection("nature")],
                       "a collection with nothing that can play is not offered")
    }

    func testAScopeHoldsItsWallpapersInLibraryOrder() {
        let fixture = input(["a", "b", "c", "d"], favorites: ["d", "b"], collections: [
            .init(id: "nature", name: "Nature", wallpaperIDs: ["c", "a"]),
        ])
        XCTAssertEqual(Model.items(fixture, scope: .all).map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(Model.items(fixture, scope: .favorites).map(\.id), ["b", "d"])
        XCTAssertEqual(Model.items(fixture, scope: .collection("nature")).map(\.id), ["a", "c"])
    }

    func testAScopeThatLostEverythingReadsAsEveryWallpaper() {
        let fixture = input(["a", "b"])
        XCTAssertEqual(Model.items(fixture, scope: .favorites).map(\.id), ["a", "b"])
        XCTAssertEqual(Model.items(fixture, scope: .collection("deleted")).map(\.id), ["a", "b"])
    }

    func testCyclingScopesWrapsAroundBothWays() {
        let scopes: [Model.Scope] = [.all, .favorites, .collection("nature")]
        XCTAssertEqual(Model.scope(after: .all, by: 1, in: scopes), .favorites)
        XCTAssertEqual(Model.scope(after: .collection("nature"), by: 1, in: scopes), .all)
        XCTAssertEqual(Model.scope(after: .all, by: -1, in: scopes), .collection("nature"))
        XCTAssertEqual(Model.scope(after: .favorites, by: 1, in: [.all]), .all, "a scope no longer offered starts from the first")
        XCTAssertEqual(Model.scope(after: .all, by: 1, in: [.all]), .all)
    }

    // MARK: Focus

    func testTheFocusStartsOnWhatTheDisplayShows() {
        let row = wallpapers(["a", "b", "c"])
        XCTAssertEqual(Model.focus(in: row, previous: nil, previousIndex: nil, shown: "c"), 2)
        XCTAssertEqual(Model.focus(in: row, previous: nil, previousIndex: nil, shown: nil), 0, "an empty display starts at the first")
        XCTAssertEqual(Model.focus(in: row, previous: nil, previousIndex: nil, shown: "gone"), 0)
        XCTAssertNil(Model.focus(in: [], previous: "a", previousIndex: 1, shown: "a"), "an empty row has no focus")
    }

    func testTheFocusFollowsItsWallpaperAndOtherwiseKeepsItsPlace() {
        let row = wallpapers(["a", "b", "c"])
        XCTAssertEqual(Model.focus(in: row, previous: "c", previousIndex: 0, shown: "a"), 2,
                       "the wallpaper it was on moved in the row")
        XCTAssertEqual(Model.focus(in: row, previous: "gone", previousIndex: 1, shown: "a"), 1,
                       "its wallpaper left the row: the one that took its place")
        XCTAssertEqual(Model.focus(in: row, previous: "gone", previousIndex: 9, shown: "a"), 2, "never past the end")
        XCTAssertEqual(Model.focus(in: row, previous: "gone", previousIndex: nil, shown: "b"), 1,
                       "a new scope without it starts on what the display shows")
    }

    func testMovingStopsAtEitherEnd() {
        XCTAssertEqual(Model.focus(2, movedBy: 1, count: 5), 3)
        XCTAssertEqual(Model.focus(4, movedBy: 1, count: 5), 4)
        XCTAssertEqual(Model.focus(1, movedBy: -5, count: 5), 0)
        XCTAssertEqual(Model.focus(1, movedBy: 50, count: 5), 4)
        XCTAssertEqual(Model.focus(3, movedBy: 1, count: 0), 0)
    }

    // MARK: Keys

    func testKeysAreReadByPosition() {
        func action(_ key: Int, command: Bool = false, option: Bool = false, shift: Bool = false) -> Model.Action? {
            Model.action(keyCode: UInt16(key), command: command, option: option, shift: shift)
        }
        XCTAssertEqual(action(kVK_LeftArrow), .move(-1))
        XCTAssertEqual(action(kVK_RightArrow), .move(1))
        XCTAssertEqual(action(kVK_LeftArrow, option: true), .move(-Model.pageStep))
        XCTAssertEqual(action(kVK_RightArrow, option: true), .move(Model.pageStep))
        XCTAssertEqual(action(kVK_PageUp), .move(-Model.pageStep))
        XCTAssertEqual(action(kVK_PageDown), .move(Model.pageStep))
        XCTAssertEqual(action(kVK_LeftArrow, command: true), .first)
        XCTAssertEqual(action(kVK_RightArrow, command: true), .last)
        XCTAssertEqual(action(kVK_Home), .first)
        XCTAssertEqual(action(kVK_End), .last)
        XCTAssertEqual(action(kVK_UpArrow), .scope(-1))
        XCTAssertEqual(action(kVK_DownArrow), .scope(1))
        XCTAssertEqual(action(kVK_Tab), .scope(1))
        XCTAssertEqual(action(kVK_Tab, shift: true), .scope(-1))
        for key in [kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space] { XCTAssertEqual(action(key), .apply) }
        XCTAssertEqual(action(kVK_Escape), .dismiss)
        XCTAssertNil(action(kVK_ANSI_A), "a letter is not the carousel's")
        XCTAssertNil(action(kVK_Delete), "nothing here removes a wallpaper")
    }

    // MARK: Scrolling

    func testATrackpadScrollAddsUpToWholeCards() {
        var stepper = Model.ScrollStepper()
        let card = Model.ScrollStepper.pointsPerCard
        XCTAssertEqual(stepper.cards(deltaX: -card / 2, deltaY: 0, isPrecise: true), 0, "not worth a card yet")
        XCTAssertEqual(stepper.cards(deltaX: -card / 2, deltaY: 0, isPrecise: true), 1, "leftwards moves on")
        XCTAssertEqual(stepper.cards(deltaX: -card * 3, deltaY: 0, isPrecise: true), 3, "a fast swipe moves several")
        XCTAssertEqual(stepper.cards(deltaX: card, deltaY: 0, isPrecise: true), -1, "rightwards moves back")
        XCTAssertEqual(stepper.cards(deltaX: 2, deltaY: -card, isPrecise: true), 1, "the axis that moved more counts")
    }

    func testChangingDirectionStartsOver() {
        var stepper = Model.ScrollStepper()
        let card = Model.ScrollStepper.pointsPerCard
        XCTAssertEqual(stepper.cards(deltaX: -card * 0.9, deltaY: 0, isPrecise: true), 0)
        XCTAssertEqual(stepper.cards(deltaX: card * 0.9, deltaY: 0, isPrecise: true), 0,
                       "the way back does not first pay off the way out")
        XCTAssertEqual(stepper.cards(deltaX: card * 0.2, deltaY: 0, isPrecise: true), -1)
    }

    func testAWheelNotchIsOneCardAndNothingIsNoCard() {
        var stepper = Model.ScrollStepper()
        XCTAssertEqual(stepper.cards(deltaX: 0, deltaY: -0.1, isPrecise: false), 1, "down moves on, however small the notch")
        XCTAssertEqual(stepper.cards(deltaX: 0, deltaY: 8, isPrecise: false), -1)
        XCTAssertEqual(stepper.cards(deltaX: 0, deltaY: 0, isPrecise: false), 0)
        XCTAssertEqual(stepper.cards(deltaX: .nan, deltaY: 0, isPrecise: true), 0)
    }

    // MARK: Display

    func testItOpensUnderThePointerWhenThatDisplayCanBeSwitched() {
        let eligible: [(id: String, physicalID: UInt32?)] = [("primary", 1), ("7", 7)]
        XCTAssertEqual(Model.display(underPointer: 7, eligible: eligible, target: "primary"), "7")
        XCTAssertEqual(Model.display(underPointer: 9, eligible: eligible, target: "primary"), "primary",
                       "the pointer is over a mirrored or disabled display: the target display")
        XCTAssertEqual(Model.display(underPointer: nil, eligible: eligible, target: "7"), "7")
        XCTAssertNil(Model.display(underPointer: 9, eligible: eligible, target: "gone"), "nothing can be switched")
        XCTAssertNil(Model.display(underPointer: nil, eligible: [("primary", nil)], target: "7"))
    }

    // MARK: Layout

    private let screen = CGSize(width: 1728, height: 1117)

    func testTheFocusedCardIsWideAndInTheMiddle() throws {
        let cards = Model.layout(count: 40, focus: 20, in: screen)
        let focused = try XCTUnwrap(cards.first(where: \.isFocused))
        let metrics = Model.Metrics(container: screen)
        XCTAssertEqual(focused.index, 20)
        XCTAssertEqual(focused.center.x, screen.width / 2, accuracy: 0.5)
        XCTAssertEqual(focused.center.y, screen.height / 2, accuracy: 0.5)
        XCTAssertEqual(focused.width, metrics.focusedWidth)
        XCTAssertEqual(focused.height, metrics.cardHeight)
        XCTAssertEqual(focused.opacity, 1)
        XCTAssertEqual(cards.filter(\.isFocused).count, 1)
        XCTAssertEqual(cards.map(\.index), cards.map(\.index).sorted(), "in row order")
        XCTAssertEqual(Set(cards.map(\.index)).count, cards.count)
    }

    func testNeighboursKeepOneGapBetweenTheirParallelSides() {
        let cards = Model.layout(count: 40, focus: 20, in: screen)
        let gap = Model.Metrics(container: screen).gap
        for (left, right) in zip(cards, cards.dropFirst()) {
            XCTAssertEqual(right.index, left.index + 1)
            // Every card leans by the same angle about its own middle, so the space between two
            // sides is the same at every height: the distance between the sides at mid-height.
            XCTAssertEqual((right.center.x - right.width / 2) - (left.center.x + left.width / 2), gap, accuracy: 0.01)
            XCTAssertEqual(left.center.y, right.center.y)
        }
    }

    func testCardsGetSmallerAndFainterGoingOutwards() throws {
        let cards = Model.layout(count: 40, focus: 20, in: screen)
        let focused = try XCTUnwrap(cards.first(where: \.isFocused))
        for side in [cards.filter { $0.offset > 0 }, cards.filter { $0.offset < 0 }.reversed()] {
            XCTAssertFalse(side.isEmpty)
            var previous = focused
            for card in side {
                XCTAssertLessThanOrEqual(card.height, previous.height)
                XCTAssertLessThan(card.width, focused.width)
                XCTAssertLessThanOrEqual(card.opacity, previous.opacity)
                XCTAssertGreaterThanOrEqual(card.height, (focused.height * Model.Metrics.smallestScale).rounded() - 1)
                XCTAssertGreaterThanOrEqual(card.opacity, 0.3)
                previous = card
            }
        }
        XCTAssertEqual(cards.first { $0.offset == 1 }?.height, cards.first { $0.offset == -1 }?.height,
                       "both sides mirror each other")
    }

    func testTheRowRunsOffBothEdgesWithOneCardBeyondEach() throws {
        let cards = Model.layout(count: 200, focus: 100, in: screen)
        func isOutside(_ card: Model.Card) -> Bool {
            let reach = card.frameSize.width / 2
            return card.center.x + reach < 0 || card.center.x - reach > screen.width
        }
        XCTAssertTrue(isOutside(try XCTUnwrap(cards.first)), "the next card to slide in from the left is already there")
        XCTAssertTrue(isOutside(try XCTUnwrap(cards.last)))
        XCTAssertEqual(cards.filter(isOutside).count, 2, "nothing is laid out farther than that")
        XCTAssertLessThanOrEqual(cards.count, 2 * Model.Metrics.reach + 1)
    }

    func testARowStopsAtItsEnds() {
        XCTAssertEqual(Model.layout(count: 3, focus: 0, in: screen).map(\.offset), [0, 1, 2])
        XCTAssertEqual(Model.layout(count: 3, focus: 2, in: screen).map(\.offset), [-2, -1, 0])
        XCTAssertEqual(Model.layout(count: 1, focus: 0, in: screen).map(\.index), [0])
        XCTAssertEqual(Model.layout(count: 3, focus: 9, in: screen).first(where: \.isFocused)?.index, 2,
                       "a focus past the end is the last card")
        XCTAssertTrue(Model.layout(count: 0, focus: 0, in: screen).isEmpty)
        XCTAssertTrue(Model.layout(count: 3, focus: 0, in: .zero).isEmpty, "nothing to lay out in before the overlay has a size")
    }

    func testTheRowFitsEveryDisplaySize() throws {
        for size in [CGSize(width: 1280, height: 720), CGSize(width: 3840, height: 2160), CGSize(width: 1080, height: 1920),
                     CGSize(width: 5120, height: 1440), CGSize(width: 640, height: 400)] {
            let metrics = Model.Metrics(container: size)
            XCTAssertLessThanOrEqual(metrics.cardHeight, size.height * 0.5, "\(size): room for the scopes above and the keys below")
            XCTAssertLessThanOrEqual(metrics.focusedWidth + metrics.cardHeight * Model.Metrics.slant, size.width,
                                     "\(size): the focused card fits the display")
            XCTAssertGreaterThan(metrics.focusedWidth, metrics.sideWidth, "\(size)")
            let focused = try XCTUnwrap(Model.layout(count: 9, focus: 4, in: size).first(where: \.isFocused))
            XCTAssertEqual(focused.frameSize.width, focused.width + focused.height * Model.Metrics.slant, accuracy: 0.01)
        }
    }
}
