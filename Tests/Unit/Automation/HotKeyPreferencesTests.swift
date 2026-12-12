import XCTest
@testable import WallpaperMachine

@MainActor
final class HotKeyPreferencesTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        defaults = try TemporaryDefaults.make(for: self).defaults
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    private let playPause = HotKey(keyCode: 35, modifiers: 6400, label: "⌃⌥⌘P")

    func testNoShortcutIsTakenUntilTheUserRecordsOne() {
        XCTAssertTrue(HotKeyPreferences(defaults: defaults).bindings.isEmpty)
    }

    func testRecordedShortcutsOutliveTheAppAndCanBeCleared() throws {
        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(playPause, for: .togglePlayback)
        XCTAssertEqual(HotKeyPreferences(defaults: defaults).bindings[.togglePlayback], playPause)
        try preferences.set(nil, for: .togglePlayback)
        XCTAssertNil(HotKeyPreferences(defaults: defaults).bindings[.togglePlayback])
    }

    func testOneCombinationServesOneActionOnly() throws {
        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(playPause, for: .togglePlayback)
        XCTAssertThrowsError(try preferences.set(playPause, for: .nextWallpaper))
        XCTAssertNil(preferences.bindings[.nextWallpaper])
        XCTAssertNoThrow(try preferences.set(playPause, for: .togglePlayback), "setting the same one again is fine")
    }

    func testARefusalIsForgottenOnceTheShortcutChanges() throws {
        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(playPause, for: .togglePlayback)
        preferences.recordFailure("taken", for: .togglePlayback)
        XCTAssertEqual(preferences.failures[.togglePlayback], "taken")
        try preferences.set(HotKey(keyCode: 45, modifiers: 6400, label: "⌃⌥⌘N"), for: .togglePlayback)
        XCTAssertNil(preferences.failures[.togglePlayback])
    }

    func testEachShortcutRunsTheCommandItNames() {
        XCTAssertEqual(Set(HotKeyAction.allCases.map(\.identifier)).count, HotKeyAction.allCases.count)
        XCTAssertFalse(HotKeyAction.allCases.contains { $0.identifier == 0 })
    }

    func testTheMuteShortcutTogglesTheMuteOfEveryWallpaper() throws {
        XCTAssertTrue(HotKeyAction.allCases.contains(.toggleMute))
        XCTAssertEqual(HotKeyAction.toggleMute.command, .toggleMute)
        XCTAssertEqual(HotKeyAction.toggleMute.identifier, 6)
        XCTAssertEqual(HotKeyAction(rawValue: "toggleMute"), .toggleMute, "the name a saved shortcut and a backup use")
        XCTAssertEqual(Set(HotKeyAction.allCases.map(\.identifier)).count, HotKeyAction.allCases.count,
                       "every shortcut keeps an identifier of its own, which is how a press finds its action")

        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(playPause, for: .toggleMute)
        XCTAssertEqual(HotKeyPreferences(defaults: defaults).bindings[.toggleMute], playPause)
        XCTAssertThrowsError(try preferences.set(playPause, for: .togglePlayback), "it shares the one-action-per-combination rule")
        XCTAssertNil(preferences.bindings[.togglePlayback])
    }

    func testTheRandomShortcutPicksFromEveryWallpaperOnTheTargetDisplay() throws {
        XCTAssertTrue(HotKeyAction.allCases.contains(.randomWallpaper))
        XCTAssertEqual(HotKeyAction.randomWallpaper.command, .random(display: nil, pool: .all))
        XCTAssertEqual(HotKeyAction.randomWallpaper.identifier, 5)
        XCTAssertEqual(HotKeyAction(rawValue: "randomWallpaper"), .randomWallpaper, "the name a saved shortcut and a backup use")

        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(playPause, for: .randomWallpaper)
        XCTAssertEqual(HotKeyPreferences(defaults: defaults).bindings[.randomWallpaper], playPause)
        XCTAssertThrowsError(try preferences.set(playPause, for: .nextWallpaper), "it shares the one-action-per-combination rule")
    }

    func testTheCarouselShortcutOpensItOverNoNamedDisplay() throws {
        XCTAssertTrue(HotKeyAction.allCases.contains(.showCarousel))
        XCTAssertEqual(HotKeyAction.showCarousel.command, .showCarousel(display: nil),
                       "no display named: the one under the pointer, or else the target display")
        XCTAssertEqual(HotKeyAction.showCarousel.identifier, 10)
        XCTAssertEqual(HotKeyAction(rawValue: "showCarousel"), .showCarousel, "the name a saved shortcut and a backup use")

        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(playPause, for: .showCarousel)
        XCTAssertEqual(HotKeyPreferences(defaults: defaults).bindings[.showCarousel], playPause)
        XCTAssertThrowsError(try preferences.set(playPause, for: .randomWallpaper), "it shares the one-action-per-combination rule")
    }

    func testNewDesktopAndPresentationHotKeysHaveStableIDsAndLayoutBindingsStayBackwardCompatible() throws {
        XCTAssertEqual(HotKeyAction.toggleDesktopWidgets.command, .toggleDesktopWidgets)
        XCTAssertEqual(HotKeyAction.toggleDesktopWidgets.identifier, 7)
        XCTAssertEqual(HotKeyAction.toggleDesktopIcons.command, .toggleDesktopIcons)
        XCTAssertEqual(HotKeyAction.toggleDesktopIcons.identifier, 8)
        XCTAssertEqual(HotKeyAction.togglePresentationMode.command, .togglePresentationMode)
        XCTAssertEqual(HotKeyAction.togglePresentationMode.identifier, 9)

        let preferences = HotKeyPreferences(defaults: defaults)
        let presentationKey = HotKey(keyCode: 35, modifiers: 6400, label: "⌃⌥⌘P")
        let layoutKey = HotKey(keyCode: 37, modifiers: 6400, label: "⌃⌥⌘L")
        try preferences.set(presentationKey, for: .togglePresentationMode)
        try preferences.set(layoutKey, forLayout: "desk-1", layoutTitles: ["desk-1": "Desk"])

        // Action and layout bindings share the one-shortcut-per-combination conflict rule.
        XCTAssertThrowsError(try preferences.set(layoutKey, for: .toggleDesktopWidgets, layoutTitles: ["desk-1": "Desk"]))
        XCTAssertThrowsError(try preferences.set(presentationKey, forLayout: "desk-2"))
        XCTAssertThrowsError(try preferences.set(layoutKey, forLayout: "desk-2", layoutTitles: ["desk-1": "Desk"]))

        // Action bindings stay isolated in `bindingsKey` (so backups remain valid); layout bindings persist separately.
        let rawActions = try JSONDecoder().decode([String: HotKey].self, from: try XCTUnwrap(defaults.data(forKey: HotKeyPreferences.bindingsKey)))
        XCTAssertEqual(Set(rawActions.keys), ["togglePresentationMode"])
        let reloaded = HotKeyPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.bindings[.togglePresentationMode], presentationKey)
        XCTAssertEqual(reloaded.layoutBindings["desk-1"], layoutKey)

        reloaded.removeLayoutBinding("desk-1")
        XCTAssertNil(HotKeyPreferences(defaults: defaults).layoutBindings["desk-1"])
    }

    /// Who a shortcut is set for: an action, or a saved display layout by its ID.
    private enum Owner {
        case action(HotKeyAction)
        case layout(String)
    }

    /// What setting a shortcut does: it is refused, naming whoever already uses the combination,
    /// it is saved, or nothing changes.
    private enum Outcome: Equatable {
        case refused(naming: String)
        case saved
        case unchanged

        /// What the refusal names, or nil when there is none.
        var named: [String]? {
            guard case .refused(let title) = self else { return nil }
            return [title]
        }
    }

    private typealias Row = (name: String, owner: Owner, hotKey: HotKey?, outcome: Outcome)

    /// Play or pause wallpapers holds ⌃⌥⌘P.
    private static let actionKey = HotKey(keyCode: 35, modifiers: 6400, label: "⌃⌥⌘P")
    /// The layout "desk", titled Desk, holds ⌃⌥⌘L.
    private static let deskKey = HotKey(keyCode: 37, modifiers: 6400, label: "⌃⌥⌘L")
    /// The layout "sofa", which has no title, holds ⌃⌥⌘S.
    private static let sofaKey = HotKey(keyCode: 1, modifiers: 6400, label: "⌃⌥⌘S")
    /// The same combinations, shown another way.
    private static let actionKeyAgain = HotKey(keyCode: 35, modifiers: 6400, label: "Control-Option-Command-P")
    private static let deskKeyAgain = HotKey(keyCode: 37, modifiers: 6400, label: "Control-Option-Command-L")
    private static let layoutTitles = ["desk": "Desk"]
    private static let actionTitle = HotKeyAction.togglePlayback.title
    private static let untitledLayout = String(localized: "Display layout")
    /// Every title a refusal could name.
    private static let titles = HotKeyAction.allCases.map(\.title) + ["Desk", untitledLayout]

    /// A combination is its key and modifiers; the label is only how the panel shows it.
    private static let rows: [Row] = [
        ("an action asks for an action's", .action(.nextWallpaper), actionKey, .refused(naming: actionTitle)),
        ("an action asks for a titled layout's", .action(.nextWallpaper), deskKey, .refused(naming: "Desk")),
        ("an action asks for an untitled layout's", .action(.nextWallpaper), sofaKey, .refused(naming: untitledLayout)),
        ("a layout asks for an action's", .layout("garden"), actionKey, .refused(naming: actionTitle)),
        ("a layout asks for a titled layout's", .layout("garden"), deskKey, .refused(naming: "Desk")),
        ("a layout asks for an untitled layout's", .layout("garden"), sofaKey, .refused(naming: untitledLayout)),
        ("an action asks for an action's shown another way",
         .action(.nextWallpaper), actionKeyAgain, .refused(naming: actionTitle)),
        ("an action asks for a layout's shown another way",
         .action(.nextWallpaper), deskKeyAgain, .refused(naming: "Desk")),
        ("a layout asks for an action's shown another way",
         .layout("garden"), actionKeyAgain, .refused(naming: actionTitle)),
        ("a layout asks for a layout's shown another way", .layout("garden"), deskKeyAgain, .refused(naming: "Desk")),
        ("an action asks for a free key with the same modifiers",
         .action(.nextWallpaper), HotKey(keyCode: 45, modifiers: 6400, label: "⌃⌥⌘N"), .saved),
        ("a layout asks for a taken key with other modifiers",
         .layout("garden"), HotKey(keyCode: 37, modifiers: 4352, label: "⌃⌘L"), .saved),
        // An owner's own combination is no conflict: again it changes nothing, shown another way
        // it is saved.
        ("an action asks for its own again", .action(.togglePlayback), actionKey, .unchanged),
        ("a layout asks for its own again", .layout("desk"), deskKey, .unchanged),
        ("an action asks for its own shown another way", .action(.togglePlayback), actionKeyAgain, .saved),
        ("a layout asks for its own shown another way", .layout("desk"), deskKeyAgain, .saved),
        // Clearing is never refused, and clearing what is not set changes nothing.
        ("an action's shortcut is cleared", .action(.togglePlayback), nil, .saved),
        ("a layout's shortcut is cleared", .layout("desk"), nil, .saved),
        ("an action without a shortcut is cleared", .action(.nextWallpaper), nil, .unchanged),
        ("a layout without a shortcut is cleared", .layout("garden"), nil, .unchanged),
    ]

    func testACombinationServesOneOwnerAndARefusalChangesNothing() throws {
        for row in Self.rows {
            let suite = try TemporaryDefaults.make(for: self).defaults
            let preferences = try Self.preferencesInUse(defaults: suite)
            let before = Shortcuts(preferences)
            let storedBefore = Self.stored(in: suite)
            let posts = ChangeCount()
            let token = NotificationCenter.default.addObserver(
                forName: HotKeyPreferences.didChangeNotification, object: preferences, queue: .main
            ) { _ in posts.value += 1 }
            let named = Self.titlesNamed(setting: row.hotKey, for: row.owner, on: preferences)
            NotificationCenter.default.removeObserver(token)

            let saved = row.outcome == .saved
            let expected = saved ? before.setting(row.hotKey, for: row.owner) : before
            let relaunched = HotKeyPreferences(defaults: suite)
            XCTAssertEqual(named, row.outcome.named, "\(row.name): what the refusal names")
            XCTAssertEqual(Shortcuts(preferences), expected, "\(row.name): what it changed")
            XCTAssertEqual(relaunched.bindings, expected.bindings, "\(row.name): what a relaunch reads")
            XCTAssertEqual(relaunched.layoutBindings, expected.layoutBindings, "\(row.name): what a relaunch reads")
            XCTAssertEqual(posts.value, saved ? 1 : 0, "\(row.name): notifications")
            if !saved { XCTAssertEqual(Self.stored(in: suite), storedBefore, "\(row.name): what is stored") }
        }
    }

    /// Preferences restored from elsewhere can hold one combination under an action and under a
    /// layout at once. Whoever else asks for it is told about the action, and each holder about
    /// the other.
    func testACombinationHeldByAnActionAndALayoutNamesTheActionFirst() throws {
        let key = Self.actionKey
        defaults.set(try JSONEncoder().encode(["togglePlayback": key]), forKey: HotKeyPreferences.bindingsKey)
        defaults.set(try JSONEncoder().encode(["desk": key]), forKey: HotKeyPreferences.layoutBindingsKey)
        let preferences = HotKeyPreferences(defaults: defaults)
        XCTAssertEqual([preferences.bindings[.togglePlayback], preferences.layoutBindings["desk"]], [key, key])
        let told: [(owner: Owner, title: String)] = [
            (.action(.nextWallpaper), Self.actionTitle),
            (.layout("garden"), Self.actionTitle),
            (.action(.togglePlayback), "Desk"),
            (.layout("desk"), Self.actionTitle),
        ]
        for (owner, title) in told {
            XCTAssertEqual(Self.titlesNamed(setting: key, for: owner, on: preferences), [title], "\(owner)")
        }
    }

    /// Preferences where Play or pause wallpapers holds ⌃⌥⌘P and the layouts "desk" and "sofa"
    /// hold ⌃⌥⌘L and ⌃⌥⌘S, and where the system refused every shortcut a row sets, so each row
    /// shows whether that refusal is forgotten.
    private static func preferencesInUse(defaults: UserDefaults) throws -> HotKeyPreferences {
        let preferences = HotKeyPreferences(defaults: defaults)
        try preferences.set(actionKey, for: .togglePlayback)
        try preferences.set(deskKey, forLayout: "desk")
        try preferences.set(sofaKey, forLayout: "sofa")
        for action in [HotKeyAction.togglePlayback, .nextWallpaper] {
            preferences.recordFailure("refused", for: action)
        }
        for layoutID in ["desk", "garden"] {
            preferences.recordLayoutFailure("refused", for: layoutID)
        }
        return preferences
    }

    /// Sets `hotKey` for `owner`, with the layouts' titles at hand: nil when that is not refused,
    /// otherwise the titles the refusal names.
    private static func titlesNamed(
        setting hotKey: HotKey?, for owner: Owner, on preferences: HotKeyPreferences
    ) -> [String]? {
        do {
            switch owner {
            case .action(let action): try preferences.set(hotKey, for: action, layoutTitles: layoutTitles)
            case .layout(let layoutID): try preferences.set(hotKey, forLayout: layoutID, layoutTitles: layoutTitles)
            }
            return nil
        } catch {
            return titles.filter { error.localizedDescription.contains($0) }
        }
    }

    /// What the preferences keep in UserDefaults, byte for byte.
    private static func stored(in defaults: UserDefaults) -> [Data?] {
        [HotKeyPreferences.bindingsKey, HotKeyPreferences.layoutBindingsKey].map { defaults.data(forKey: $0) }
    }

    /// What setting a shortcut can change while the app runs: the shortcuts, and the refusals the
    /// system reported.
    private struct Shortcuts: Equatable {
        var bindings: [HotKeyAction: HotKey]
        var layoutBindings: [String: HotKey]
        var failures: [HotKeyAction: String]
        var layoutFailures: [String: String]

        @MainActor init(_ preferences: HotKeyPreferences) {
            bindings = preferences.bindings
            layoutBindings = preferences.layoutBindings
            failures = preferences.failures
            layoutFailures = preferences.layoutFailures
        }

        /// These shortcuts once `owner` has `hotKey`: its shortcut replaced, its refusal forgotten.
        func setting(_ hotKey: HotKey?, for owner: Owner) -> Shortcuts {
            var next = self
            switch owner {
            case .action(let action):
                next.bindings[action] = hotKey
                next.failures[action] = nil
            case .layout(let layoutID):
                next.layoutBindings[layoutID] = hotKey
                next.layoutFailures[layoutID] = nil
            }
            return next
        }
    }
}

private final class ChangeCount: @unchecked Sendable {
    var value = 0
}
