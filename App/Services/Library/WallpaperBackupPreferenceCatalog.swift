import Foundation

/// The preferences a backup carries, each with the check its value has to pass before a restore
/// writes it. This table is the allowlist: a key leaves this Mac in a backup, and comes back
/// from one, because it has a row here.
///
/// Deliberately enumerated. Cookies, login/session state, SteamCMD paths, update history,
/// diagnostics and caches must never enter a backup through a broad defaults prefix, and a store
/// does not add its own keys: what may leave is read, and reviewed, in this one table.
enum WallpaperBackupPreferenceCatalog {
    static let rules: [WallpaperBackupPreferenceRule] =
        library + desktop + playlists + automation + appearance + playback + panel + retired

    static let allowedKeys = Set(rules.map(\.key))

    /// Should two rows ever name one key, the first is used: a trap here would be a crash on the
    /// launch that applies a pending restore. `WallpaperBackupPreferenceCatalogTests` fails on
    /// such a pair instead.
    private static let rulesByKey = Dictionary(rules.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })

    /// Validate at the restore boundary, rather than letting stores silently hydrate defaults.
    static func validate(_ value: Any, forKey key: String) throws {
        guard let rule = rulesByKey[key] else {
            // A key without a row. A restore refuses it before it asks about its value, so only
            // a direct caller gets here, and it gets the answer it always got: a Boolean passes
            // and nothing else does.
            guard StrictJSONValue.bool(value) != nil else { throw invalidValue }
            return
        }
        guard try rule.accepts(value) else { throw invalidValue }
    }

    private static var invalidValue: WallpaperBackupFailure {
        WallpaperBackupFailure(message: String(localized: "The backup contains an invalid preference value."))
    }

    // MARK: - The rows

    private static let library: [WallpaperBackupPreferenceRule] = [
        .json(WallpaperCollectionStore.storageKey, [WallpaperCollection].self) { collections, _ in
            areIdentities(collections.map(\.id))
                && collections.allSatisfy { isName($0.name) && areIdentities($0.wallpaperIDs) }
        },
        .json(WallpaperMetadataStore.storageKey, [String: WallpaperMetadata].self) { _, data in
            try recordsByIdentity(in: data, meet: WallpaperMetadata.rawSchema)
        },
        .archive(WallpaperPresetStore.preferenceKey) { try WallpaperPresetStore.validateArchiveData($0) },
        .json(StillImagePlacementStore.storageKey, PlacementArchive.self) { archive, _ in
            archive.version == 1 && areIdentities(Array(archive.placements.keys))
                && archive.placements.values.allSatisfy { areIdentities(Array($0.keys)) }
        },
        .archive(VideoTrimStore.storageKey) { try VideoTrimStore.validateArchiveData($0) },
        .json(PanelPreferences.favoritesKey, [String].self) { ids, _ in areIdentities(ids) },
        .value(ClientPaths.assetsPathKey, .string { !$0.contains("\0") && $0.utf8.count <= 1024 }),
    ]

    private static let desktop: [WallpaperBackupPreferenceRule] = [
        .value(DisplaySpanStore.enabledKey, .bool),
        .archive(WallpaperDisplayLayoutStore.storageKey) { _ = try WallpaperDisplayLayoutStore.decode($0) },
        .archive(DesktopWidgetStore.storageKey) { _ = try DesktopWidgetStore.decode($0) },
        .archive(LockScreenWallpaperService.lockScreenSourcesPreference) { _ = try LockScreenModeSources.decode($0) },
        .archive(LockScreenWallpaperService.screenSaverSourcesPreference) { _ = try LockScreenModeSources.decode($0) },
    ]

    private static let playlists: [WallpaperBackupPreferenceRule] = [
        .json(PlaylistStore.plansKey, [PlaylistPlan].self) { plans, data in
            // The ids are judged before the bytes are read a second time, as they always were.
            guard areIdentities(plans.map(\.id)),
                  let records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return false }
            return zip(plans, records).allSatisfy { plan, record in
                isName(plan.name) && playlist.accepts(record["playlist"] as Any)
            }
        },
        .json(PlaylistStore.playlistsKey, [String: DisplayPlaylist].self) { _, data in
            try recordsByIdentity(in: data, meet: playlist)
        },
        WallpaperBackupPreferenceRule(key: PlaylistStore.nextChangeKey) { value in
            guard let dates = value as? [String: Any] else { return false }
            return areIdentities(Array(dates.keys)) && dates.values.allSatisfy { StrictJSONValue.number($0) != nil }
        },
    ]

    // `UserShortcutStore.storageKey` has no row on purpose: it stays on this Mac, so a backup from
    // outside can never arm an `app:` or `shortcut:` action.
    private static let automation: [WallpaperBackupPreferenceRule] = [
        .archive(WallpaperAutomationStore.configurationsKey) { try WallpaperAutomationStore.validateConfigurations($0) },
        .json(WallpaperAutomationStore.locationKey, WallpaperSolarLocation.self) { location, _ in location.isValid },
        .json(WallpaperAutomationStore.solarKey, WallpaperSolarSettings.self) { solar, _ in solar.isValid },
        .json(HotKeyPreferences.bindingsKey, [String: HotKey].self) { bindings, _ in
            bindings.keys.allSatisfy { HotKeyAction(rawValue: $0) != nil }
                && bindings.values.allSatisfy { $0.keyCode <= 127 && $0.label.count <= 128 && !$0.label.contains("\0") }
        },
    ]

    private static let appearance: [WallpaperBackupPreferenceRule] = [
        .value(AppThemeStore.defaultsKey, .object(theme)),
        .value(AppLanguageStore.defaultsKey, .string { $0 == "system" || AppLanguage.named($0) != nil }),
        .value(AppLanguageStore.appleLanguagesKey, .strings { languages in
            languages.count <= 32 && languages.allSatisfy { !$0.isEmpty && !$0.contains("\0") && $0.count <= 128 }
        }),
    ]

    private static let playback: [WallpaperBackupPreferenceRule] = [
        .value(PlaybackPreferences.displaySleepKey, .choice(DisplaySleepAction.self)),
        .value(PlaybackPreferences.otherAudioKey, .choice(OtherAudioAction.self)),
        .value(PlaybackPreferences.otherAudioVolumeKey, .integer { PlaybackPreferences.otherAudioVolumeRange.contains($0) }),
        .value(PlaybackPreferences.otherAppInFrontKey, .choice(OtherAppInFrontAction.self)),
        .value(PlaybackPreferences.desktopCoveredKey, .choice(DesktopCoveredAction.self)),
        .json(PlaybackPreferences.appRulesKey, [AppRule].self) { rules, _ in
            areIdentities(rules.map { $0.id.uuidString })
                && rules.allSatisfy { isIdentity($0.bundleIdentifier) && !$0.name.contains("\0") }
        },
        .value(PlaybackPreferences.lowPowerModeKey, .choice(SystemConditionAction.self)),
        .value(PlaybackPreferences.thermalKey, .choice(SystemConditionAction.self)),
        .value(PlaybackPreferences.lowBatteryActionKey, .choice(SystemConditionAction.self)),
        .value(PlaybackPreferences.lowBatteryThresholdKey, .integer { PlaybackPreferences.lowBatteryThresholds.contains($0) }),
        .value(PlaybackPreferences.inactivityActionKey, .choice(InactivityAction.self)),
        .value(PlaybackPreferences.inactivityMinutesKey, .integer { PlaybackPreferences.inactivityMinuteChoices.contains($0) }),
        .value(PlaybackPreferences.playOnlyOnActiveDisplayKey, .bool),
        .value(PlaybackPreferences.hideWindowsForScreenTimeKey, .bool),
        .value(PlaybackPreferences.switchTransitionStyleKey, .choice(SwitchTransitionStyle.self)),
        .value(PlaybackPreferences.switchTransitionDurationKey, .number {
            PlaybackPreferences.switchTransitionDurationRange.contains($0)
        }),
    ]

    private static let panel: [WallpaperBackupPreferenceRule] = [
        .value(PanelPreferences.hideAfterActivatingKey, .bool),
        .value(PanelPreferences.tileZoomKey, .integer { TileZoom.steps.contains($0) }),
        .value(PanelPreferences.libraryPreviewsOnHoverKey, .bool),
        .value(PanelPreferences.carouselAnimatedPreviewsKey, .bool),
        .value(MenuBarIconVisibility.defaultsKey, .bool),
        .value(StatusItemClick.defaultsKey, .choice(StatusItemClick.self)),
        .value(MenuBarEnergyPreference.defaultsKey, .bool),
        .value(WorkshopSearchTranslator.enabledKey, .bool),
        .value(PixivSearchTranslator.enabledKey, .bool),
        .value(WorkshopStore.concurrentDownloadsKey, .integer { WorkshopDownloadManager.concurrentDownloadRange.contains($0) }),
        .value(WorkshopUpdateStore.automaticKey, .bool),
    ]

    /// No longer read since filters became a popover; still accepted so that backups made by
    /// earlier versions, which carry them, keep restoring.
    private static let retired: [WallpaperBackupPreferenceRule] = [
        .value("WallpaperMachine.workshopFiltersCollapsed", .bool),
        .value("WallpaperMachine.installedFiltersCollapsed", .bool),
        .value("WallpaperMachine.pixivFiltersCollapsed", .bool),
    ]

    // MARK: - What a backup of this Mac may name

    /// An id as this Mac's stores write one.
    @Sendable private static func isIdentity(_ id: String) -> Bool {
        !id.isEmpty && !id.contains("\0") && id.utf8.count <= 1024
    }

    /// Ids that are each one a store wrote, and no two of them alike.
    private static func areIdentities(_ ids: [String]) -> Bool {
        Set(ids).count == ids.count && ids.allSatisfy(isIdentity)
    }

    /// The name of a collection or a saved playlist: one line of at most 128 characters.
    private static func isName(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= 128
            && !text.contains(where: { $0.isNewline || $0 == "\0" })
    }

    /// A playlist in a backup: any id a store wrote, and no limit of its own on a list.
    private static let playlist = DisplayPlaylist.rawSchema(
        DisplayPlaylist.RawIdentifiers(wallpaper: isIdentity, record: isIdentity)
    )

    /// The saved theme: each field against the choices the app offers.
    private static let theme = RawJSONSchema(fields: [
        "mode": .choice(AppThemePreferences.Mode.self),
        "accent": .string { AppThemePreferences.validAccent($0) },
        "tone": .choice(AppThemePreferences.Tone.self),
        "icon": .choice(AppThemePreferences.Icon.self),
        "halloween": .choice(AppThemePreferences.Halloween.self),
        "christmas": .choice(AppThemePreferences.Christmas.self),
        "windowStyle": .choice(AppThemePreferences.WindowStyle.self),
        "glassTransparency": .string { AppThemePreferences.parseGlassTransparency($0) != nil },
    ])

    /// Records kept by id, read from the bytes a second time after the decoder took them, because
    /// the decoder puts a default where `schema` refuses the field.
    private static func recordsByIdentity(in data: Data, meet schema: RawJSONSchema) throws -> Bool {
        guard let records = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return records.allSatisfy { isIdentity($0.key) && schema.accepts($0.value) }
    }

    private struct PlacementArchive: Decodable {
        var version: Int
        var placements: [String: [String: StillImagePlacement]]
    }
}
