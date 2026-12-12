import Foundation
import XCTest
@testable import WallpaperMachine

/// What a backup may carry from this Mac's preferences: the keys, and for each key a value the app
/// stores under it and values it never would.
@MainActor
final class WallpaperBackupPreferenceCatalogTests: XCTestCase {
    /// What refuses a value.
    private enum Refusal {
        /// The backup, with its one sentence for a preference value it cannot use.
        case backup
        /// `JSONDecoder`, before the backup has looked at the value.
        case decoder
        /// The store or type that owns the value, with an error of its own.
        case owner(any Error.Type)
    }

    private struct Refused {
        let value: Any
        let refusal: Refusal

        init(_ value: Any, by refusal: Refusal = .backup) {
            self.value = value
            self.refusal = refusal
        }
    }

    private struct Row {
        let key: String
        /// A value the app stores under the key.
        let stored: Any
        /// Other values that restore: the ends of a range, an empty list, what only an older
        /// version wrote.
        var alsoRestored: [Any] = []
        /// Values no version of the app stores there.
        let refused: [Refused]
    }

    private struct PresetArchive: Encodable {
        var version = 1
        var items: [WallpaperPropertyPreset]
    }

    private struct PlacementArchive: Encodable {
        var version = 1
        var placements: [String: [String: StillImagePlacement]]
    }

    private struct TrimArchive: Encodable {
        var version = 1
        var ranges: [String: VideoTrimRange]
    }

    private let encoder = JSONEncoder()

    private func json(_ text: String) -> Data { Data(text.utf8) }

    /// The failure a backup reports for a preference value it cannot use, taken from the reading
    /// of a value that is not wrapped the way `encode` wraps one.
    private var invalidValue: WallpaperBackupFailure? {
        let unwrapped = try? PropertyListSerialization.data(fromPropertyList: ["other": true], format: .binary, options: 0)
        do { _ = try WallpaperBackupPreferences.decode(unwrapped ?? Data()) } catch { return error as? WallpaperBackupFailure }
        return nil
    }

    private func assertRefused(_ refused: Refused, forKey key: String, line: UInt = #line) {
        let label = "\(key): \(refused.value)"
        XCTAssertThrowsError(try WallpaperBackupPreferences.validate(refused.value, forKey: key), label, line: line) { error in
            switch refused.refusal {
            case .backup: XCTAssertEqual(error as? WallpaperBackupFailure, invalidValue, label, line: line)
            case .decoder: XCTAssertTrue(error is DecodingError, "\(label) threw \(error)", line: line)
            case .owner(let type): XCTAssertTrue(Swift.type(of: error) == type, "\(label) threw \(error)", line: line)
            }
        }
    }

    // MARK: - The table

    /// A rotating smart playlist with every field set, as `PlaylistStore` encodes one.
    private var playlist: DisplayPlaylist {
        var playlist = DisplayPlaylist()
        playlist.mode = .rotate
        playlist.source = .smart
        playlist.order = .shuffle
        playlist.interval = 45
        playlist.waitsForClipEnd = true
        playlist.skipRecentDays = 7
        playlist.preferHigherRated = true
        playlist.smartQuery = SmartPlaylistQuery(
            requiredTags: ["Cyberpunk"], excludedTags: ["Bright"], types: [.scene, .video],
            minimumRating: 4, maximumEnergy: .medium, favoritesOnly: true, excludeMature: true)
        playlist.wallpaperIDs = ["101", "pixiv-9988"]
        playlist.collectionID = "collection-one"
        playlist.planID = "plan-1"
        playlist.dayWallpaperID = "101"
        playlist.nightWallpaperID = "pixiv-9988"
        playlist.dayStart = 6 * 60 + 30
        playlist.nightStart = 20 * 60
        return playlist
    }

    private func libraryRows() throws -> [Row] {
        let collection = WallpaperCollection(id: "collection-one", name: "Calm", wallpaperIDs: ["101", "pixiv-9988"])
        let preset = WallpaperPropertyPreset(
            id: "00000000-0000-4000-8000-000000000001", wallpaperID: "101", name: "My preset",
            properties: [WallpaperPresetProperty(id: "speed", kind: "slider", value: .number(1.25), usesDefault: false, retainedPath: nil)])
        return [
            Row(key: "WallpaperMachine.collections", stored: try encoder.encode([collection]), alsoRestored: [json("[]")], refused: [
                Refused(try encoder.encode([collection, collection])),
                Refused(json(#"[{"id":"","name":"Calm","wallpaperIDs":[]}]"#)),
                Refused(json(#"[{"id":"c","name":" ","wallpaperIDs":[]}]"#)),
                Refused(json(#"[{"id":"c","name":"Calm\nNight","wallpaperIDs":[]}]"#)),
                Refused(try encoder.encode([WallpaperCollection(id: "c", name: String(repeating: "n", count: 129), wallpaperIDs: [])])),
                Refused(json(#"[{"id":"c","name":"Calm","wallpaperIDs":["101","101"]}]"#)),
                Refused(json(#"[{"id":"c","name":"Missing members"}]"#), by: .decoder),
                Refused([["id": "c", "name": "Calm", "wallpaperIDs": [String]()] as [String: Any]]),
            ]),
            Row(key: "WallpaperMachine.wallpaperMetadata", stored: try encoder.encode([
                "101": WallpaperMetadata(customTags: ["Cyberpunk", "Rain"], rating: 5, note: "Great at night"),
                "pixiv-9988": WallpaperMetadata(excludedFromRotation: true),
            ]), alsoRestored: [json("{}")], refused: [
                Refused(json(#"{"":{"rating":3}}"#)),
                Refused(json(#"{"101":{"rating":6}}"#)),
                Refused(json(#"{"101":[]}"#), by: .decoder),
                Refused(json("[]"), by: .decoder),
                Refused("rating"),
            ]),
            Row(key: "WallpaperMachine.wallpaperPresets", stored: try encoder.encode(PresetArchive(items: [preset])), refused: [
                Refused(json(#"{"version":2,"items":[]}"#), by: .owner(WallpaperPresetError.self)),
                Refused(json("not json"), by: .decoder),
                Refused("presets"),
            ]),
            Row(key: "WallpaperMachine.imagePlacements", stored: try encoder.encode(PlacementArchive(
                placements: ["image-1": ["primary": try StillImagePlacement(x: 0.5, y: 0.25, zoom: 1.5)]]
            )), refused: [
                Refused(json(#"{"version":2,"placements":{}}"#)),
                Refused(json(#"{"version":1,"placements":{"":{}}}"#)),
                Refused(json(#"{"version":1,"placements":{"image-1":{"":{"x":0.5,"y":0.5,"zoom":1}}}}"#)),
                Refused(json(#"{"version":1,"placements":{"image-1":{"primary":{"x":2,"y":0.5,"zoom":1}}}}"#),
                        by: .owner(StillImagePlacement.Failure.self)),
                Refused(json(#"{"placements":{}}"#), by: .decoder),
            ]),
            Row(key: "WallpaperMachine.videoTrimRanges", stored: try encoder.encode(TrimArchive(
                ranges: ["101": try VideoTrimRange(startSeconds: 1.5, endSeconds: 12)]
            )), refused: [
                Refused(json(#"{"version":2,"ranges":{}}"#)),
                Refused(json(#"{"version":1,"ranges":{"a/b":{"startSeconds":0,"endSeconds":5}}}"#)),
                Refused(json(#"{"version":1,"ranges":{"101":{"startSeconds":5,"endSeconds":5.2}}}"#),
                        by: .owner(VideoTrimRange.Failure.self)),
                Refused(json("[]"), by: .decoder),
                Refused("trims"),
            ]),
            Row(key: "WallpaperMachineAssetsPath", stored: "/Volumes/Games/SteamLibrary/steamapps/common/wallpaper_engine/assets",
                alsoRestored: [""], refused: [
                Refused("/Volumes/Games\0/assets"),
                Refused(String(repeating: "a", count: 1025)),
                Refused(Data("/Volumes/Games".utf8)),
            ]),
        ]
    }

    private func desktopRows() throws -> [Row] {
        let layout = WallpaperDisplayLayout(
            id: "layout-1", name: "Work Desk",
            assignments: [WallpaperDisplayAssignment(displayID: "primary", displayTitle: "Studio Display", wallpaperID: "101")],
            autoApplyOnConnect: true)
        let widget = DesktopWidget(id: "00000000-0000-4000-8000-0000000000B1", kind: .time)
        var oversizedWidget = widget
        oversizedWidget.size = 9999
        let sources = LockScreenModeSources(
            allDisplays: .wallpaper("101"), usesPerDisplay: true,
            perDisplay: ["37D8832A-2D66-02CA-B9F7-8F30A301B230": .playlist("plan-1")])
        return [
            Row(key: "WallpaperMachine.displaySpanEnabled", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.displayLayouts", stored: try encoder.encode([layout]), refused: [
                Refused(json(#"[{"id":"layout-1","name":"Empty","assignments":[]}]"#), by: .owner(WallpaperDisplayLayoutError.self)),
                Refused(json("{}"), by: .decoder),
                Refused("layouts"),
            ]),
            Row(key: "WallpaperMachine.desktopWidgets", stored: try encoder.encode([widget]), refused: [
                Refused(try encoder.encode([oversizedWidget]), by: .owner(DesktopWidgetError.self)),
                Refused(json("{}"), by: .decoder),
                Refused("widgets"),
            ]),
            Row(key: "WallpaperMachine.lockScreenSources", stored: try encoder.encode(sources), refused: [
                Refused(json(#"{"allDisplays":{"kind":"wallpaper","id":""}}"#)),
                Refused(json(#"{"allDisplays":{"kind":"sameAsDesktop"},"extra":1}"#)),
                Refused(json(#"{"allDisplays":{"kind":"video"}}"#), by: .decoder),
                Refused("sources"),
            ]),
            Row(key: "WallpaperMachine.screenSaverSources", stored: try encoder.encode(LockScreenModeSources()), refused: [
                Refused(json(#"{"perDisplay":{"":{"kind":"sameAsDesktop"}}}"#)),
                Refused(json(#"{"usesPerDisplay":"yes"}"#), by: .decoder),
            ]),
        ]
    }

    private func playlistRows() throws -> [Row] {
        let plan = PlaylistPlan(id: "plan-1", name: "Night Chill", playlist: playlist)
        return [
            Row(key: "WallpaperMachine.playlistPlans", stored: try encoder.encode([plan]), alsoRestored: [json("[]")], refused: [
                Refused(try encoder.encode([plan, plan])),
                Refused(try encoder.encode([PlaylistPlan(id: "plan-1", name: " ", playlist: playlist)])),
                Refused(try encoder.encode([PlaylistPlan(id: "plan-1", name: String(repeating: "n", count: 129), playlist: playlist)])),
                Refused(try encoder.encode([PlaylistPlan(id: "", name: "Night Chill", playlist: playlist)])),
                Refused(json(#"[{"id":"plan-1","name":"Night Chill","playlist":{"mode":"unknown"}}]"#)),
                Refused(json(#"[{"id":"plan-1","name":"Night Chill"}]"#), by: .decoder),
                Refused([["id": "plan-1", "name": "Night Chill"]]),
            ]),
            Row(key: "WallpaperMachine.playlists", stored: try encoder.encode(["primary": playlist, "display-2": DisplayPlaylist()]),
                alsoRestored: [json("{}"), json(#"{"screen":{}}"#)], refused: [
                Refused(json(#"{"":{}}"#)),
                Refused(json(#"{"screen":{"interval":0}}"#)),
                Refused(json(#"{"screen":7}"#), by: .decoder),
                Refused(json("[]"), by: .decoder),
                Refused(["screen": [String: Any]()]),
            ]),
            Row(key: "WallpaperMachine.playlistNextChange", stored: ["primary": 1_800_000_000.5, "display-2": 1_800_003_600.0],
                alsoRestored: [[String: Double](), ["primary": 1_800_000_000]], refused: [
                Refused(["primary": true]),
                Refused(["primary": "soon"]),
                Refused(["": 1_800_000_000.5]),
                Refused(["primary\0": 1_800_000_000.5]),
                Refused([String(repeating: "d", count: 1025): 1_800_000_000.5]),
                Refused(["primary": Double.infinity]),
                Refused(["primary": Double.nan]),
                Refused(1_800_000_000.5),
            ]),
        ]
    }

    private func automationRows() throws -> [Row] {
        var automation = DisplayWallpaperAutomation()
        automation.mode = .appearance
        automation.light = WallpaperAutomationTarget(kind: .wallpaper, id: "101")
        automation.dark = WallpaperAutomationTarget(kind: .playlist, id: "plan-1")
        var targetless = automation
        targetless.light = WallpaperAutomationTarget(kind: .wallpaper, id: "")
        var solar = WallpaperSolarSettings()
        solar.source = .fixed
        solar.fixedSunriseMinute = 6 * 60 + 30
        var endlessDay = solar
        endlessDay.fixedSunriseMinute = 24 * 60
        var misplaced = solar
        misplaced.location = WallpaperSolarLocation(latitude: 100, longitude: 0)
        let hotKey = HotKey(keyCode: 35, modifiers: 6400, label: "⌃⌥⌘P")
        return [
            Row(key: "WallpaperMachine.automaticWallpapers", stored: try encoder.encode(["primary": automation]), refused: [
                Refused(try encoder.encode(["primary": targetless]), by: .owner(AutomationError.self)),
                Refused(try encoder.encode(["": automation]), by: .owner(AutomationError.self)),
                Refused(json(#"{"primary":{"mode":"unknown","rules":[],"revision":0}}"#), by: .decoder),
                Refused("rules"),
            ]),
            Row(key: "WallpaperMachine.solarLocation", stored: try encoder.encode(WallpaperSolarLocation(latitude: 1.35, longitude: 103.82)), refused: [
                Refused(json(#"{"latitude":100,"longitude":0}"#)),
                Refused(json(#"{"latitude":"north","longitude":0}"#), by: .decoder),
                Refused("1.35,103.82"),
            ]),
            Row(key: "WallpaperMachine.solarSettings", stored: try encoder.encode(solar), refused: [
                Refused(try encoder.encode(endlessDay)),
                Refused(try encoder.encode(misplaced)),
                Refused(json("[]"), by: .decoder),
            ]),
            Row(key: "WallpaperMachine.hotKeys", stored: try encoder.encode(["togglePlayback": hotKey]), alsoRestored: [json("{}")], refused: [
                Refused(try encoder.encode(["selfDestruct": hotKey])),
                Refused(try encoder.encode(["togglePlayback": HotKey(keyCode: 128, modifiers: 0, label: "P")])),
                Refused(try encoder.encode(["togglePlayback": HotKey(keyCode: 35, modifiers: 0, label: String(repeating: "P", count: 129))])),
                Refused(try encoder.encode(["togglePlayback": HotKey(keyCode: 35, modifiers: 0, label: "P\0")])),
                Refused(json(#"{"togglePlayback":{"keyCode":"oops","modifiers":0,"label":"P"}}"#), by: .decoder),
            ]),
        ]
    }

    private func appearanceRows() -> [Row] {
        let theme = [
            "mode": "dark", "accent": "#d9363e", "tone": "cool", "icon": "night", "halloween": "off",
            "christmas": "always", "windowStyle": "liquidGlass", "glassTransparency": "65",
        ]
        return [
            Row(key: "WallpaperMachine.appTheme", stored: theme, alsoRestored: [[String: String](), ["accent": "#D9363E"]], refused: [
                Refused(["mode": "sepia"]),
                Refused(["accent": "red"]),
                Refused(["tone": "loud"]),
                Refused(["icon": "dusk"]),
                Refused(["halloween": "never"]),
                Refused(["christmas": "festive"]),
                Refused(["windowStyle": "acrylic"]),
                Refused(["glassTransparency": "101"]),
                Refused(["unknownKey": "value"]),
                Refused(["glassTransparency": 65]),
                Refused("dark"),
            ]),
            Row(key: "WallpaperMachine.appLanguage", stored: "ko", alsoRestored: ["system"], refused: [
                Refused("klingon"), Refused(""), Refused(["ko"]),
            ]),
            Row(key: "AppleLanguages", stored: ["ko", "en-SG", "zh-Hans-SG"], alsoRestored: [[String]()], refused: [
                Refused(Array(repeating: "en", count: 33)),
                Refused([""]),
                Refused(["ko\0"]),
                Refused([String(repeating: "k", count: 129)]),
                Refused("ko"),
            ]),
        ]
    }

    private func playbackRows() throws -> [Row] {
        let rule = AppRule(
            id: try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")),
            bundleIdentifier: "com.apple.Safari", name: "Safari", condition: .frontmost, action: .pause)
        var anonymous = rule
        anonymous.bundleIdentifier = ""
        var unprintable = rule
        unprintable.name = "Safari\0"
        return [
            Row(key: "WallpaperMachine.displaySleepAction", stored: "stop", refused: [Refused("nap"), Refused(true)]),
            Row(key: "WallpaperMachine.otherAudioAction", stored: "reduceVolume", refused: [Refused("louder"), Refused(1)]),
            Row(key: "WallpaperMachine.otherAudioVolume", stored: 45, alsoRestored: [0, 100], refused: [
                Refused(101), Refused(-1), Refused(30.5), Refused("30"), Refused(true),
            ]),
            Row(key: "WallpaperMachine.otherAppInFrontAction", stored: "pauseOnBattery", refused: [Refused("pauseOnAC")]),
            Row(key: "WallpaperMachine.desktopCoveredAction", stored: "reduceVolume", refused: [Refused("stop")]),
            Row(key: "WallpaperMachine.appRules", stored: try encoder.encode([rule]), alsoRestored: [json("[]")], refused: [
                Refused(try encoder.encode([rule, rule])),
                Refused(try encoder.encode([anonymous])),
                Refused(try encoder.encode([unprintable])),
                Refused(json(#"[{"id":"not-uuid"}]"#), by: .decoder),
                Refused("rules"),
            ]),
            Row(key: "WallpaperMachine.lowPowerModeAction", stored: "reduceQuality", refused: [Refused("reducedQuality")]),
            Row(key: "WallpaperMachine.thermalAction", stored: "pause", refused: [Refused("nap")]),
            Row(key: "WallpaperMachine.lowBatteryAction", stored: "stop", refused: [Refused("mute")]),
            Row(key: "WallpaperMachine.lowBatteryThreshold", stored: 30, alsoRestored: [10, 20], refused: [
                Refused(25), Refused(20.5), Refused(true),
            ]),
            Row(key: "WallpaperMachine.inactivityAction", stored: "stop", refused: [Refused("reduceQuality")]),
            Row(key: "WallpaperMachine.inactivityMinutes", stored: 30, alsoRestored: [5, 60], refused: [
                Refused(20), Refused(10.5), Refused(true),
            ]),
            Row(key: "WallpaperMachine.playOnlyOnActiveDisplay", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.hideWindowsForScreenTime", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.switchTransitionStyle", stored: "zoomFade", refused: [Refused("ripple")]),
            Row(key: "WallpaperMachine.switchTransitionDuration", stored: 0.85, alsoRestored: [0.15, 2], refused: [
                Refused(0.14), Refused(2.01), Refused("0.5"), Refused(true), Refused(Double.nan), Refused(Double.infinity),
            ]),
        ]
    }

    private func panelRows() throws -> [Row] {
        [
            Row(key: "WallpaperMachine.favoriteWallpaperIDs", stored: try encoder.encode(["101", "pixiv-9988"]), alsoRestored: [json("[]")], refused: [
                Refused(json(#"["101","101"]"#)),
                Refused(json(#"[""]"#)),
                Refused(json(#"{"101":true}"#), by: .decoder),
                Refused(["101"]),
            ]),
            Row(key: "WallpaperMachine.hideAfterActivating", stored: false, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.tileZoom", stored: 2, alsoRestored: [-1, NSNumber(value: 1.0)], refused: [
                Refused(3), Refused(-2), Refused(1.5), Refused("1"), Refused(true),
            ]),
            Row(key: "WallpaperMachine.libraryPreviewsOnHover", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.carouselAnimatedPreviews", stored: false, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.showMenuBarIcon", stored: false, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.statusItemClick", stored: "menu", refused: [Refused("popover"), Refused(true)]),
            Row(key: "WallpaperMachine.menuBarEnergy", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.translatesWorkshopSearches", stored: false, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.translatesPixivSearches", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.concurrentDownloads", stored: 3, alsoRestored: [1, 6], refused: [
                Refused(0), Refused(7), Refused(2.5), Refused("3"), Refused(true),
            ]),
            Row(key: "WallpaperMachine.workshopUpdateChecks", stored: false, refused: [Refused(NSNumber(value: 1))]),
        ]
    }

    /// The panel stopped reading these when the filters became a popover. Backups made before
    /// that carry them.
    private func retiredRows() -> [Row] {
        [
            Row(key: "WallpaperMachine.workshopFiltersCollapsed", stored: true, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.installedFiltersCollapsed", stored: false, refused: [Refused(NSNumber(value: 1))]),
            Row(key: "WallpaperMachine.pixivFiltersCollapsed", stored: true, refused: [Refused(NSNumber(value: 1))]),
        ]
    }

    private func rows() throws -> [Row] {
        try libraryRows() + desktopRows() + playlistRows() + automationRows() + appearanceRows() + playbackRows()
            + panelRows() + retiredRows()
    }

    // MARK: - Tests

    /// These strings are inside the backup files users keep: a key may be added on purpose, and
    /// one that is renamed or dropped stops older backups from restoring.
    func testAllowlistIsExactlyTheseKeys() {
        XCTAssertEqual(WallpaperBackupPreferences.allowedKeys.sorted(), [
            "AppleLanguages",
            "WallpaperMachine.appLanguage",
            "WallpaperMachine.appRules",
            "WallpaperMachine.appTheme",
            "WallpaperMachine.automaticWallpapers",
            "WallpaperMachine.carouselAnimatedPreviews",
            "WallpaperMachine.collections",
            "WallpaperMachine.concurrentDownloads",
            "WallpaperMachine.desktopCoveredAction",
            "WallpaperMachine.desktopWidgets",
            "WallpaperMachine.displayLayouts",
            "WallpaperMachine.displaySleepAction",
            "WallpaperMachine.displaySpanEnabled",
            "WallpaperMachine.favoriteWallpaperIDs",
            "WallpaperMachine.hideAfterActivating",
            "WallpaperMachine.hideWindowsForScreenTime",
            "WallpaperMachine.hotKeys",
            "WallpaperMachine.imagePlacements",
            "WallpaperMachine.inactivityAction",
            "WallpaperMachine.inactivityMinutes",
            "WallpaperMachine.installedFiltersCollapsed",
            "WallpaperMachine.libraryPreviewsOnHover",
            "WallpaperMachine.lockScreenSources",
            "WallpaperMachine.lowBatteryAction",
            "WallpaperMachine.lowBatteryThreshold",
            "WallpaperMachine.lowPowerModeAction",
            "WallpaperMachine.menuBarEnergy",
            "WallpaperMachine.otherAppInFrontAction",
            "WallpaperMachine.otherAudioAction",
            "WallpaperMachine.otherAudioVolume",
            "WallpaperMachine.pixivFiltersCollapsed",
            "WallpaperMachine.playOnlyOnActiveDisplay",
            "WallpaperMachine.playlistNextChange",
            "WallpaperMachine.playlistPlans",
            "WallpaperMachine.playlists",
            "WallpaperMachine.screenSaverSources",
            "WallpaperMachine.showMenuBarIcon",
            "WallpaperMachine.solarLocation",
            "WallpaperMachine.solarSettings",
            "WallpaperMachine.statusItemClick",
            "WallpaperMachine.switchTransitionDuration",
            "WallpaperMachine.switchTransitionStyle",
            "WallpaperMachine.thermalAction",
            "WallpaperMachine.tileZoom",
            "WallpaperMachine.translatesPixivSearches",
            "WallpaperMachine.translatesWorkshopSearches",
            "WallpaperMachine.videoTrimRanges",
            "WallpaperMachine.wallpaperMetadata",
            "WallpaperMachine.wallpaperPresets",
            "WallpaperMachine.workshopFiltersCollapsed",
            "WallpaperMachine.workshopUpdateChecks",
            "WallpaperMachineAssetsPath",
        ])
    }

    /// A key has one row. The lookup takes the first of two rather than trap, so a second row
    /// for a key is caught here.
    func testNoTwoRowsNameOneKey() {
        let keys = WallpaperBackupPreferenceCatalog.rules.map(\.key)
        let repeated = Dictionary(grouping: keys, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()

        XCTAssertEqual(repeated, [])
        XCTAssertEqual(Set(keys), WallpaperBackupPreferences.allowedKeys)
    }

    func testEveryKeyAcceptsAStoredValueAndRejectsAWrongOne() throws {
        XCTAssertNotNil(invalidValue)
        let rows = try rows()
        XCTAssertEqual(rows.map(\.key).sorted(), WallpaperBackupPreferences.allowedKeys.sorted(), "one row for every allowed key")
        for row in rows {
            XCTAssertNoThrow(try WallpaperBackupPreferences.validate(row.stored, forKey: row.key), row.key)
            for value in row.alsoRestored {
                XCTAssertNoThrow(try WallpaperBackupPreferences.validate(value, forKey: row.key), "\(row.key): \(value)")
            }
            XCTAssertFalse(row.refused.isEmpty, row.key)
            for refused in row.refused { assertRefused(refused, forKey: row.key) }
        }
    }

    /// What the app stores is what a backup carries and what a restore reads back: only the
    /// allowed keys leave the preferences, and each value passes the restore's check as it was.
    func testWhatTheAppStoresIsExportedAndPassesTheRestoreCheckUnchanged() throws {
        let (defaults, domain) = try TemporaryDefaults.make(for: self)
        let rows = try rows()
        for row in rows { defaults.set(row.stored, forKey: row.key) }
        defaults.set("sensitive cookie", forKey: "WallpaperMachine.steamCookie")
        for key in WallpaperBackupPreferences.localRecoveryKeys { defaults.set(Data("local state".utf8), forKey: key) }

        let export = try WallpaperBackupPreferences(defaults: defaults, domainName: domain)

        XCTAssertEqual(export.values.keys.sorted(), WallpaperBackupPreferences.allowedKeys.sorted())
        for row in rows {
            let restored = try WallpaperBackupPreferences.decode(XCTUnwrap(export.values[row.key], row.key))
            XCTAssertNoThrow(try WallpaperBackupPreferences.validate(restored, forKey: row.key), row.key)
            XCTAssertEqual(restored as? NSObject, row.stored as? NSObject, row.key)
        }
    }

    /// A key that is not on the allowlist is judged as a switch: a Boolean passes and nothing else
    /// does. The restore never asks, because it refuses such a key before it looks at the value.
    func testAKeyOffTheAllowlistIsJudgedAsABoolean() {
        XCTAssertNotNil(invalidValue)
        let offTheList = ["WallpaperMachine.notAPreference", WallpaperAutomationStore.handledKey, ""]
        for key in offTheList {
            XCTAssertFalse(WallpaperBackupPreferences.allowedKeys.contains(key), key)
            for value: Any in [true, false, NSNumber(value: true)] {
                XCTAssertNoThrow(try WallpaperBackupPreferences.validate(value, forKey: key), "\(key): \(value)")
            }
            for value: Any in [NSNumber(value: 1), 0, 1.0, "true", Data("true".utf8), [true], NSNull()] {
                assertRefused(Refused(value), forKey: key)
            }
        }
    }

    /// A whole-number preference takes a number without a fractional part, however it is stored,
    /// and neither a Boolean nor a number that has no whole value.
    func testAWholeNumberPreferenceRefusesFractionsNonFiniteNumbersAndBooleans() {
        let key = "WallpaperMachine.otherAudioVolume"
        let twoToThe63rd = 9_223_372_036_854_775_808.0
        for value: Any in [3, 3.0, NSNumber(value: 3), NSNumber(value: 3.0), NSNumber(value: Float(3)), NSNumber(value: UInt8(3))] {
            XCTAssertNoThrow(try WallpaperBackupPreferences.validate(value, forKey: key), "\(value)")
        }
        let refused: [Any] = [
            Double.infinity, -Double.infinity, Double.nan, 1e300, twoToThe63rd, 3.5, true,
            NSNumber(value: Double.infinity), NSNumber(value: -Double.infinity), NSNumber(value: Double.nan),
            NSNumber(value: 1e300), NSNumber(value: twoToThe63rd), NSNumber(value: UInt64(1) << 63),
            NSNumber(value: 3.5), NSNumber(value: true),
        ]
        for value in refused { assertRefused(Refused(value), forKey: key) }
    }
}
