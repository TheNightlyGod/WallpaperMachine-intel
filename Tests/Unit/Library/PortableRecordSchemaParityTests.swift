import Foundation
import XCTest
@testable import WallpaperMachine

/// What the app's two import boundaries answer for the same raw record: the restore check of a
/// backup (`WallpaperBackupPreferences.validate`) and the check of a sync folder's snapshot
/// (`SyncFolderService.parseAndValidate`).
///
/// Both stand in front of decoders that repair a bad value instead of refusing it, so both read
/// the raw JSON of a wallpaper's metadata, a playlist and a smart query field by field. They are
/// meant to agree on everything but the ids: a backup takes any id this Mac's stores wrote, a
/// snapshot only ids that are safe to carry to another Mac. Every row states both answers, and a
/// row where one side accepts what the other refuses says why.
final class PortableRecordSchemaParityTests: XCTestCase {
    /// What the backup answers for a preference value.
    private enum Backup: Equatable {
        case restores
        /// Its one sentence for a preference value it cannot use.
        case refuses
        /// `JSONDecoder` throws: the backup decodes the typed value before it reads the raw one.
        case decoderThrows
        case other(String)
    }

    /// What the sync folder answers for a snapshot, and with which of its errors.
    private enum Sync: Equatable {
        case accepts
        case invalidPlaylist
        case invalidMetadata
        case invalidTrim
        /// The error for a snapshot beyond the depth or item limits.
        case oversized
        /// `JSONDecoder` cannot read the snapshot, after the raw checks let it through.
        case undecodable
        case other(String)
    }

    private struct Row {
        /// One record as JSON text.
        let record: String
        let backup: Backup
        let sync: Sync
        /// Why the sides differ, or what else is worth knowing about the row.
        let note: String?

        init(_ record: String, _ backup: Backup, _ sync: Sync, _ note: String? = nil) {
            self.record = record
            self.backup = backup
            self.sync = sync
            self.note = note
        }

        var label: String {
            let text = record.count > 96 ? "\(record.prefix(64))… (\(record.count) characters)" : record
            return note.map { "\(text): \($0)" } ?? text
        }

        var sidesDiffer: Bool { (backup == .restores) != (sync == .accepts) }
    }

    /// The preferences of a backup that carry these records.
    private enum Preference: String {
        /// Metadata by wallpaper id.
        case metadata = "WallpaperMachine.wallpaperMetadata"
        /// A playlist by display.
        case playlists = "WallpaperMachine.playlists"
        /// The saved playlists, each with a playlist inside.
        case plans = "WallpaperMachine.playlistPlans"
    }

    /// A sync folder's snapshot holding nothing but what a test puts in it, each part as JSON text.
    private struct Snapshot {
        var favorites = "[]"
        var metadata = "{}"
        var playlists = "[]"
        var videoTrims = "{}"

        var data: Data {
            Data("""
                {"format":"app.wallpapermachine.sync-snapshot","schemaVersion":1,"exportedAt":"2026-11-26T00:00:00Z",\
                "deviceName":"Mac","appVersion":"2.3.0","displays":[],"workshopItems":[],"favorites":\(favorites),\
                "collections":[],"metadata":\(metadata),"playlists":\(playlists),"presets":[],"widgets":[],"layouts":[],\
                "videoTrims":\(videoTrims)}
                """.utf8)
        }
    }

    // MARK: - Wallpaper metadata

    private static let metadataRows: [Row] = [
        Row("{}", .restores, .accepts),
        Row(#"{"mood":"calm"}"#, .refuses, .invalidMetadata),
        Row("[]", .decoderThrows, .invalidMetadata),
        Row(#""rated""#, .decoderThrows, .invalidMetadata),
        Row("7", .decoderThrows, .invalidMetadata),
        Row("null", .decoderThrows, .invalidMetadata),

        Row(#"{"customTags":[]}"#, .restores, .accepts),
        Row(#"{"customTags":["Cyberpunk","a/b"," padded "]}"#, .restores, .accepts),
        Row(#"{"customTags":\#(tags(32))}"#, .restores, .accepts),
        Row(#"{"customTags":\#(tags(33))}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":[\#(text(64))]}"#, .restores, .accepts),
        Row(#"{"customTags":[\#(text(65))]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":[""]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":[" "]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":["Rain","rain"]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":[" Rain ","Rain"]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":["two\nlines"]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":["nul\u0000"]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":[1]}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":"Rain"}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":{}}"#, .refuses, .invalidMetadata),
        Row(#"{"customTags":null}"#, .refuses, .invalidMetadata),

        Row(#"{"rating":null}"#, .restores, .accepts),
        Row(#"{"rating":1}"#, .restores, .accepts),
        Row(#"{"rating":5}"#, .restores, .accepts),
        Row(#"{"rating":3.0}"#, .restores, .accepts),
        Row(#"{"rating":0}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":6}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":3.5}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":1e300}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":9223372036854775808}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":true}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":"3"}"#, .refuses, .invalidMetadata),
        Row(#"{"rating":[3]}"#, .refuses, .invalidMetadata),

        Row(#"{"note":null}"#, .restores, .accepts),
        Row(#"{"note":""}"#, .restores, .accepts),
        Row(#"{"note":"two\nlines"}"#, .restores, .accepts),
        Row(#"{"note":\#(text(280))}"#, .restores, .accepts),
        Row(#"{"note":\#(text(281))}"#, .refuses, .invalidMetadata),
        Row(#"{"note":"nul\u0000"}"#, .refuses, .invalidMetadata),
        Row(#"{"note":5}"#, .refuses, .invalidMetadata),
        Row(#"{"note":true}"#, .refuses, .invalidMetadata),
        Row(#"{"note":["Great at night"]}"#, .refuses, .invalidMetadata),

        Row(#"{"excludedFromRotation":true}"#, .restores, .accepts),
        Row(#"{"excludedFromRotation":false}"#, .restores, .accepts),
        Row(#"{"excludedFromRotation":1}"#, .refuses, .invalidMetadata),
        Row(#"{"excludedFromRotation":0}"#, .refuses, .invalidMetadata),
        Row(#"{"excludedFromRotation":"true"}"#, .refuses, .invalidMetadata),
        Row(#"{"excludedFromRotation":null}"#, .refuses, .invalidMetadata),
    ]

    // MARK: - Playlists

    /// Every choice the app knows, one row each.
    private static let playlistChoiceRows: [Row] =
        PlaylistMode.allCases.map { Row(#"{"mode":"\#($0.rawValue)"}"#, .restores, .accepts) }
        + PlaylistSource.allCases.map { Row(#"{"source":"\#($0.rawValue)"}"#, .restores, .accepts) }
        + PlaylistOrder.allCases.map { Row(#"{"order":"\#($0.rawValue)"}"#, .restores, .accepts) }
        + PlaylistTrigger.allCases.map { Row(#"{"trigger":"\#($0.rawValue)"}"#, .restores, .accepts) }

    private static let playlistRows: [Row] = [
        Row("{}", .restores, .accepts),
        Row(#"{"shuffle":true}"#, .refuses, .invalidPlaylist),
        Row("[]", .decoderThrows, .invalidPlaylist),
        Row(#""rotate""#, .decoderThrows, .invalidPlaylist),
        Row("7", .decoderThrows, .invalidPlaylist),
        Row("null", .decoderThrows, .invalidPlaylist),

        Row(#"{"mode":"Rotate"}"#, .refuses, .invalidPlaylist),
        Row(#"{"mode":""}"#, .refuses, .invalidPlaylist),
        Row(#"{"mode":1}"#, .refuses, .invalidPlaylist),
        Row(#"{"mode":null}"#, .refuses, .invalidPlaylist),
        Row(#"{"source":"everything"}"#, .refuses, .invalidPlaylist),
        Row(#"{"source":["all"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"source":null}"#, .refuses, .invalidPlaylist),
        Row(#"{"order":"random"}"#, .refuses, .invalidPlaylist),
        Row(#"{"order":true}"#, .refuses, .invalidPlaylist),
        Row(#"{"order":null}"#, .refuses, .invalidPlaylist),
        Row(#"{"trigger":"login"}"#, .refuses, .invalidPlaylist),
        Row(#"{"trigger":5}"#, .refuses, .invalidPlaylist),
        Row(#"{"trigger":null}"#, .refuses, .invalidPlaylist),

        Row(#"{"waitsForClipEnd":true,"preferHigherRated":false}"#, .restores, .accepts),
        Row(#"{"waitsForClipEnd":1}"#, .refuses, .invalidPlaylist),
        Row(#"{"waitsForClipEnd":"true"}"#, .refuses, .invalidPlaylist),
        Row(#"{"waitsForClipEnd":null}"#, .refuses, .invalidPlaylist),
        Row(#"{"preferHigherRated":0}"#, .refuses, .invalidPlaylist),
        Row(#"{"preferHigherRated":"yes"}"#, .refuses, .invalidPlaylist),
        Row(#"{"preferHigherRated":null}"#, .refuses, .invalidPlaylist),

        Row(#"{"interval":1}"#, .restores, .accepts),
        Row(#"{"interval":10080}"#, .restores, .accepts),
        Row(#"{"interval":3.0}"#, .restores, .accepts),
        Row(#"{"interval":0}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":10081}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":-1}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":3.5}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":1e300}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":9223372036854775808}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":true}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":"30"}"#, .refuses, .invalidPlaylist),
        Row(#"{"interval":null}"#, .refuses, .invalidPlaylist),

        Row(#"{"skipRecentDays":0}"#, .restores, .accepts),
        Row(#"{"skipRecentDays":365}"#, .restores, .accepts),
        Row(#"{"skipRecentDays":7.0}"#, .restores, .accepts),
        Row(#"{"skipRecentDays":-1}"#, .refuses, .invalidPlaylist),
        Row(#"{"skipRecentDays":366}"#, .refuses, .invalidPlaylist),
        Row(#"{"skipRecentDays":0.5}"#, .refuses, .invalidPlaylist),
        Row(#"{"skipRecentDays":false}"#, .refuses, .invalidPlaylist),
        Row(#"{"skipRecentDays":"7"}"#, .refuses, .invalidPlaylist),
        Row(#"{"skipRecentDays":null}"#, .refuses, .invalidPlaylist),

        Row(#"{"dayStart":0,"nightStart":1439}"#, .restores, .accepts),
        Row(#"{"dayStart":390.0}"#, .restores, .accepts),
        Row(#"{"dayStart":-1}"#, .refuses, .invalidPlaylist),
        Row(#"{"dayStart":1440}"#, .refuses, .invalidPlaylist),
        Row(#"{"dayStart":6.5}"#, .refuses, .invalidPlaylist),
        Row(#"{"dayStart":true}"#, .refuses, .invalidPlaylist),
        Row(#"{"dayStart":"06:30"}"#, .refuses, .invalidPlaylist),
        Row(#"{"dayStart":null}"#, .refuses, .invalidPlaylist),
        Row(#"{"nightStart":-1}"#, .refuses, .invalidPlaylist),
        Row(#"{"nightStart":1440}"#, .refuses, .invalidPlaylist),
        Row(#"{"nightStart":19.5}"#, .refuses, .invalidPlaylist),
        Row(#"{"nightStart":false}"#, .refuses, .invalidPlaylist),
        Row(#"{"nightStart":null}"#, .refuses, .invalidPlaylist),

        Row(#"{"smartQuery":null}"#, .restores, .accepts),
        Row(#"{"smartQuery":{}}"#, .restores, .accepts),
        Row(#"{"smartQuery":[]}"#, .refuses, .invalidPlaylist),
        Row(#"{"smartQuery":"tags"}"#, .refuses, .invalidPlaylist),
        Row(#"{"smartQuery":true}"#, .refuses, .invalidPlaylist),
    ]

    // MARK: - The ids a playlist names

    private static let wallpaperListRows: [Row] = [
        Row(#"{"wallpaperIDs":[]}"#, .restores, .accepts),
        Row(#"{"wallpaperIDs":["101","pixiv-9988"]}"#, .restores, .accepts),
        Row(#"{"wallpaperIDs":["a","A"]}"#, .restores, .accepts),
        Row(#"{"wallpaperIDs":\#(ids(10_000))}"#, .restores, .accepts),
        Row(#"{"wallpaperIDs":\#(ids(10_001))}"#, .restores, .invalidPlaylist,
            "a snapshot's list stops at 10,000 wallpapers; a backup has no limit of its own"),
        Row(#"{"wallpaperIDs":["a/b"]}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no path separator"),
        Row(#"{"wallpaperIDs":[" 101 "]}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no space around it"),
        Row(#"{"wallpaperIDs":["101","101"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"wallpaperIDs":[""]}"#, .refuses, .invalidPlaylist),
        Row(#"{"wallpaperIDs":["nul\u0000"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"wallpaperIDs":[101]}"#, .refuses, .invalidPlaylist),
        Row(#"{"wallpaperIDs":"101"}"#, .refuses, .invalidPlaylist),
        Row(#"{"wallpaperIDs":{}}"#, .refuses, .invalidPlaylist),
        Row(#"{"wallpaperIDs":null}"#, .refuses, .invalidPlaylist),
    ]

    /// The day and the night wallpaper: a wallpaper id, or null for none.
    private static let wallpaperIdentifierRows: [Row] = ["dayWallpaperID", "nightWallpaperID"].flatMap { field -> [Row] in [
        Row(#"{"\#(field)":null}"#, .restores, .accepts),
        Row(#"{"\#(field)":"101"}"#, .restores, .accepts),
        Row(#"{"\#(field)":"pixiv-9988"}"#, .restores, .accepts),
        Row(#"{"\#(field)":\#(text(256))}"#, .restores, .accepts),
        Row(#"{"\#(field)":\#(text(257))}"#, .restores, .invalidPlaylist, "a portable wallpaper id is at most 256 bytes; a backup allows 1,024"),
        Row(#"{"\#(field)":"a/b"}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no path separator"),
        Row(#"{"\#(field)":"a\\b"}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no path separator"),
        Row(#"{"\#(field)":"a:b"}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no colon, so no URL or shortcut scheme"),
        Row(#"{"\#(field)":".."}"#, .restores, .invalidPlaylist, "a portable wallpaper id is not a step to the parent folder"),
        Row(#"{"\#(field)":"a..b"}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no two dots in a row"),
        Row(#"{"\#(field)":"~x"}"#, .restores, .invalidPlaylist, "a portable wallpaper id does not start at the home folder"),
        Row(#"{"\#(field)":" 101 "}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no space around it"),
        Row(#"{"\#(field)":"a\nb"}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no control character"),
        Row(#"{"\#(field)":"a\tb"}"#, .restores, .invalidPlaylist, "a portable wallpaper id has no control character"),
        Row(#"{"\#(field)":""}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":"nul\u0000"}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":\#(text(1025))}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":101}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":["101"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":true}"#, .refuses, .invalidPlaylist),
    ] }

    /// The collection a playlist draws from and the saved playlist it came from: a record id, or
    /// null for none. A portable record id is looser than a portable wallpaper id.
    private static let recordIdentifierRows: [Row] = ["collectionID", "planID"].flatMap { field -> [Row] in [
        Row(#"{"\#(field)":null}"#, .restores, .accepts),
        Row(#"{"\#(field)":"collection-one"}"#, .restores, .accepts),
        Row(#"{"\#(field)":" a "}"#, .restores, .accepts),
        Row(#"{"\#(field)":"a:b"}"#, .restores, .accepts),
        Row(#"{"\#(field)":"a..b"}"#, .restores, .accepts),
        Row(#"{"\#(field)":"~x"}"#, .restores, .accepts),
        Row(#"{"\#(field)":"a\tb"}"#, .restores, .accepts),
        Row(#"{"\#(field)":\#(text(128))}"#, .restores, .accepts),
        Row(#"{"\#(field)":\#(text(129))}"#, .restores, .invalidPlaylist, "a portable record id is at most 128 bytes; a backup allows 1,024"),
        Row(#"{"\#(field)":"a/b"}"#, .restores, .invalidPlaylist, "a portable record id has no path separator"),
        Row(#"{"\#(field)":"a\\b"}"#, .restores, .invalidPlaylist, "a portable record id has no path separator"),
        Row(#"{"\#(field)":".."}"#, .restores, .invalidPlaylist, "a portable record id is not a step to the parent folder"),
        Row(#"{"\#(field)":"a\nb"}"#, .restores, .invalidPlaylist, "a portable record id is one line"),
        Row(#"{"\#(field)":""}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":"nul\u0000"}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":\#(text(1025))}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":7}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":["collection-one"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":false}"#, .refuses, .invalidPlaylist),
    ] }

    // MARK: - Smart queries

    private static let metadataErrorNote = "the sync folder reports a smart query's tag list with its metadata error"

    /// Each record is the query of a playlist.
    private static let smartQueryRows: [Row] = [
        Row("{}", .restores, .accepts),
        Row(#"{"mood":"calm"}"#, .refuses, .invalidPlaylist),
    ] + ["requiredTags", "excludedTags"].flatMap { field -> [Row] in [
        Row(#"{"\#(field)":[]}"#, .restores, .accepts),
        Row(#"{"\#(field)":["Cyberpunk","a/b"," padded "]}"#, .restores, .accepts),
        Row(#"{"\#(field)":\#(tags(32))}"#, .restores, .accepts),
        Row(#"{"\#(field)":\#(tags(33))}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":[\#(text(64))]}"#, .restores, .accepts),
        Row(#"{"\#(field)":[\#(text(65))]}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":[""]}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":["Rain","rain"]}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":[" Rain ","Rain"]}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":["two\nlines"]}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":["nul\u0000"]}"#, .refuses, .invalidMetadata, metadataErrorNote),
        Row(#"{"\#(field)":[1]}"#, .refuses, .invalidPlaylist, "a list that is not of strings is the playlist's error"),
        Row(#"{"\#(field)":"Rain"}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":{}}"#, .refuses, .invalidPlaylist),
        Row(#"{"\#(field)":null}"#, .refuses, .invalidPlaylist),
    ] } + SmartWallpaperType.allCases.map { Row(#"{"types":["\#($0.rawValue)"]}"#, .restores, .accepts) } + [
        Row(#"{"types":[]}"#, .restores, .accepts),
        Row(#"{"types":["scene","video","web","still"]}"#, .restores, .accepts),
        Row(#"{"types":["scene","scene"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"types":["audio"]}"#, .refuses, .invalidPlaylist),
        Row(#"{"types":[1]}"#, .refuses, .invalidPlaylist),
        Row(#"{"types":"scene"}"#, .refuses, .invalidPlaylist),
        Row(#"{"types":null}"#, .refuses, .invalidPlaylist),

        Row(#"{"minimumRating":null}"#, .restores, .accepts),
        Row(#"{"minimumRating":1}"#, .restores, .accepts),
        Row(#"{"minimumRating":5}"#, .restores, .accepts),
        Row(#"{"minimumRating":4.0}"#, .restores, .accepts),
        Row(#"{"minimumRating":0}"#, .refuses, .invalidPlaylist),
        Row(#"{"minimumRating":6}"#, .refuses, .invalidPlaylist),
        Row(#"{"minimumRating":4.5}"#, .refuses, .invalidPlaylist),
        Row(#"{"minimumRating":true}"#, .refuses, .invalidPlaylist),
        Row(#"{"minimumRating":"4"}"#, .refuses, .invalidPlaylist),

        Row(#"{"maximumEnergy":null}"#, .restores, .accepts),
        Row(#"{"maximumEnergy":"low"}"#, .restores, .accepts),
        Row(#"{"maximumEnergy":"medium"}"#, .restores, .accepts),
        Row(#"{"maximumEnergy":"high"}"#, .restores, .accepts),
        Row(#"{"maximumEnergy":"extreme"}"#, .refuses, .invalidPlaylist),
        Row(#"{"maximumEnergy":1}"#, .refuses, .invalidPlaylist),
        Row(#"{"maximumEnergy":true}"#, .refuses, .invalidPlaylist),

        Row(#"{"favoritesOnly":true,"excludeMature":false}"#, .restores, .accepts),
        Row(#"{"favoritesOnly":1}"#, .refuses, .invalidPlaylist),
        Row(#"{"favoritesOnly":"true"}"#, .refuses, .invalidPlaylist),
        Row(#"{"favoritesOnly":null}"#, .refuses, .invalidPlaylist),
        Row(#"{"excludeMature":0}"#, .refuses, .invalidPlaylist),
        Row(#"{"excludeMature":"no"}"#, .refuses, .invalidPlaylist),
        Row(#"{"excludeMature":null}"#, .refuses, .invalidPlaylist),
    ]

    private static var playlistTables: [[Row]] {
        [playlistChoiceRows, playlistRows, wallpaperListRows, wallpaperIdentifierRows, recordIdentifierRows]
    }

    // MARK: - Building records

    /// A JSON list of `count` different tags.
    private static func tags(_ count: Int) -> String {
        "[" + (0..<count).map { "\"tag\($0)\"" }.joined(separator: ",") + "]"
    }

    /// A JSON list of `count` different wallpaper ids.
    private static func ids(_ count: Int) -> String {
        "[" + (1...count).map { "\"\($0)\"" }.joined(separator: ",") + "]"
    }

    /// A JSON string of `length` characters, each one byte.
    private static func text(_ length: Int) -> String {
        "\"" + String(repeating: "n", count: length) + "\""
    }

    private static func plan(_ playlist: String, id: String = "plan-1") -> String {
        #"{"id":"\#(id)","name":"Plan","playlist":\#(playlist)}"#
    }

    // MARK: - Asking both sides

    /// The failure a backup reports for a preference value it cannot use, taken from the reading
    /// of a value that is not wrapped the way `encode` wraps one.
    private let invalidValue: WallpaperBackupFailure? = {
        let unwrapped = try? PropertyListSerialization.data(fromPropertyList: ["other": true], format: .binary, options: 0)
        do { _ = try WallpaperBackupPreferences.decode(unwrapped ?? Data()) } catch { return error as? WallpaperBackupFailure }
        return nil
    }()

    private func service(_ limits: SyncFolderLimits = .init()) -> SyncFolderService {
        // Checking a snapshot's bytes reads and writes nothing; the folder is never created.
        SyncFolderService(supportRoot: FileManager.default.temporaryDirectory.appendingPathComponent("portable-record-parity"), limits: limits)
    }

    private func failure(of snapshot: Data, limits: SyncFolderLimits = .init()) -> SyncFolderFailure? {
        do { _ = try service(limits).parseAndValidate(data: snapshot) } catch { return error as? SyncFolderFailure }
        return nil
    }

    /// Each sync error, taken from a snapshot that is wrong in one plain way, far from any record.
    private lazy var syncErrors: [(failure: SyncFolderFailure?, answer: Sync)] = [
        (failure(of: Snapshot(playlists: "{}").data), .invalidPlaylist),
        (failure(of: Snapshot(metadata: "[]").data), .invalidMetadata),
        (failure(of: Snapshot(videoTrims: "[]").data), .invalidTrim),
        (failure(of: Snapshot(favorites: #"["101"]"#).data, limits: SyncFolderLimits(maximumFavorites: 0)), .oversized),
        (failure(of: Data("{}".utf8)), .undecodable),
    ]

    private func backup(_ json: String, as preference: Preference) -> Backup {
        do {
            try WallpaperBackupPreferences.validate(Data(json.utf8), forKey: preference.rawValue)
            return .restores
        } catch let failure as WallpaperBackupFailure {
            return failure == invalidValue ? .refuses : .other("\(failure)")
        } catch is DecodingError {
            return .decoderThrows
        } catch {
            return .other("\(type(of: error))")
        }
    }

    private func sync(_ snapshot: Snapshot, limits: SyncFolderLimits = .init()) -> Sync {
        do {
            _ = try service(limits).parseAndValidate(data: snapshot.data)
            return .accepts
        } catch {
            guard let failure = error as? SyncFolderFailure else { return .other("\(type(of: error))") }
            return syncErrors.first { $0.failure == failure }?.answer ?? .other("\(failure)")
        }
    }

    private func assertMetadata(_ rows: [Row]) {
        for row in rows {
            let records = #"{"101":\#(row.record)}"#
            XCTAssertEqual(backup(records, as: .metadata), row.backup, "backup: \(row.label)")
            XCTAssertEqual(sync(Snapshot(metadata: records)), row.sync, "sync: \(row.label)")
        }
    }

    /// A playlist reaches a backup twice, as a display's playlist and inside a saved one, and both
    /// must give the row's one answer.
    private func assertPlaylists(_ rows: [Row]) {
        for row in rows {
            let plans = "[\(Self.plan(row.record))]"
            XCTAssertEqual(backup(#"{"primary":\#(row.record)}"#, as: .playlists), row.backup,
                           "backup, a display's playlist: \(row.label)")
            XCTAssertEqual(backup(plans, as: .plans), row.backup, "backup, a saved playlist: \(row.label)")
            XCTAssertEqual(sync(Snapshot(playlists: plans)), row.sync, "sync: \(row.label)")
        }
    }

    // MARK: - Tests

    func testTheSyncErrorsAreFiveDifferentOnes() {
        let failures = syncErrors.compactMap(\.failure)
        XCTAssertEqual(failures.count, syncErrors.count, "a snapshot meant to be refused was accepted")
        for (index, failure) in failures.enumerated() {
            XCTAssertFalse(failures[..<index].contains(failure), "\(failure) stands for two answers")
        }
        XCTAssertNotNil(invalidValue)
    }

    func testMetadataRecords() {
        assertMetadata(Self.metadataRows)
    }

    func testPlaylistRecords() {
        for rows in Self.playlistTables { assertPlaylists(rows) }
    }

    func testSmartQueries() {
        assertPlaylists(Self.smartQueryRows.map { Row(#"{"smartQuery":\#($0.record)}"#, $0.backup, $0.sync, $0.note) })
    }

    func testEveryRowWhereTheSidesDifferSaysWhy() {
        let rows = Self.metadataRows + Self.smartQueryRows + Self.playlistTables.joined()
        let unexplained = rows.filter { $0.sidesDiffer && $0.note == nil }.map(\.record)
        XCTAssertEqual(unexplained, [])
        // The ids are the only place where they differ.
        XCTAssertEqual(Set(rows.filter(\.sidesDiffer).compactMap { $0.record.split(separator: "\"").first { $0.hasSuffix("ID") || $0.hasSuffix("IDs") } }),
                       ["wallpaperIDs", "dayWallpaperID", "nightWallpaperID", "collectionID", "planID"])
    }

    func testWhatTheModelsEncodeIsAcceptedByBothSides() throws {
        var playlist = DisplayPlaylist()
        playlist.mode = .dayNight
        playlist.source = .smart
        playlist.order = .shuffle
        playlist.trigger = .unlock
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
        let metadata = WallpaperMetadata(customTags: ["Cyberpunk", "Rain"], rating: 5, note: "Great at night", excludedFromRotation: true)
        let encoder = JSONEncoder()
        assertPlaylists(try [DisplayPlaylist(), playlist].map {
            Row(String(decoding: try encoder.encode($0), as: UTF8.self), .restores, .accepts)
        })
        assertMetadata(try [WallpaperMetadata(), metadata].map {
            Row(String(decoding: try encoder.encode($0), as: UTF8.self), .restores, .accepts)
        })
    }

    /// JSON cannot write infinity or NaN; a number too large for a `Double` is the nearest a file
    /// comes to one. Which reader stops it is Foundation's business and differs between macOS
    /// versions, so these rows state only that neither side lets one through.
    func testANumberThatIsNotFiniteGetsPastNeitherSide() {
        for number in ["1e999", "-1e999", "NaN"] {
            let metadata = #"{"101":{"rating":\#(number)}}"#
            let playlist = #"{"interval":\#(number)}"#
            let plans = "[\(Self.plan(playlist))]"
            XCTAssertNotEqual(backup(metadata, as: .metadata), .restores, "backup: rating \(number)")
            XCTAssertNotEqual(backup(#"{"primary":\#(playlist)}"#, as: .playlists), .restores, "backup: interval \(number)")
            XCTAssertNotEqual(backup(plans, as: .plans), .restores, "backup: a saved playlist's interval \(number)")
            XCTAssertNotEqual(sync(Snapshot(metadata: metadata)), .accepts, "sync: rating \(number)")
            XCTAssertNotEqual(sync(Snapshot(playlists: plans)), .accepts, "sync: interval \(number)")
        }
    }

    /// The key a record is stored under: a wallpaper id for metadata, a display for a playlist, its
    /// own id for a saved playlist. A backup reads all three alike.
    func testRecordKeys() {
        let rows: [(id: String, backup: Backup, metadataKey: Sync, planID: Sync)] = [
            ("101", .restores, .accepts, .accepts),
            ("pixiv-9988", .restores, .accepts, .accepts),
            ("", .refuses, .invalidMetadata, .invalidPlaylist),
            (#"nul\u0000"#, .refuses, .invalidMetadata, .invalidPlaylist),
            ("a/b", .restores, .invalidMetadata, .invalidPlaylist),
            (#"a\\b"#, .restores, .invalidMetadata, .invalidPlaylist),
            ("..", .restores, .invalidMetadata, .invalidPlaylist),
            (#"a\nb"#, .restores, .invalidMetadata, .invalidPlaylist),
            (" 101 ", .restores, .invalidMetadata, .accepts),
            ("a:b", .restores, .invalidMetadata, .accepts),
            ("a..b", .restores, .invalidMetadata, .accepts),
            ("~x", .restores, .invalidMetadata, .accepts),
            (#"a\tb"#, .restores, .invalidMetadata, .accepts),
            (String(repeating: "n", count: 128), .restores, .accepts, .accepts),
            (String(repeating: "n", count: 129), .restores, .accepts, .invalidPlaylist),
            (String(repeating: "n", count: 256), .restores, .accepts, .invalidPlaylist),
            (String(repeating: "n", count: 257), .restores, .invalidMetadata, .invalidPlaylist),
            (String(repeating: "n", count: 1024), .restores, .invalidMetadata, .invalidPlaylist),
            (String(repeating: "n", count: 1025), .refuses, .invalidMetadata, .invalidPlaylist),
        ]
        for row in rows {
            let label = row.id.count > 32 ? "an id of \(row.id.count) bytes" : "the id \"\(row.id)\""
            let records = #"{"\#(row.id)":{}}"#
            let plans = "[\(Self.plan("{}", id: row.id))]"
            XCTAssertEqual(backup(records, as: .metadata), row.backup, "backup, metadata under \(label)")
            XCTAssertEqual(backup(records, as: .playlists), row.backup, "backup, a display named by \(label)")
            XCTAssertEqual(backup(plans, as: .plans), row.backup, "backup, a saved playlist with \(label)")
            XCTAssertEqual(sync(Snapshot(metadata: records)), row.metadataKey, "sync, metadata under \(label)")
            XCTAssertEqual(sync(Snapshot(playlists: plans)), row.planID, "sync, a saved playlist with \(label)")
        }
    }

    /// What holds the records belongs to each side alone: a snapshot counts them against its
    /// limits before it reads one, and names its error by what was wrong first.
    func testWhatASnapshotHoldsItsRecordsIn() {
        let badTags = #"{"smartQuery":{"requiredTags":[""]}}"#
        let badMode = #"{"mode":"spin"}"#
        let small = SyncFolderLimits(maximumCollectionWallpapers: 2, maximumMetadataEntries: 1, maximumPlaylists: 1)
        let rows: [(label: String, snapshot: Snapshot, limits: SyncFolderLimits, sync: Sync)] = [
            ("metadata as a list", Snapshot(metadata: "[]"), .init(), .invalidMetadata),
            ("metadata as null", Snapshot(metadata: "null"), .init(), .invalidMetadata),
            ("as many metadata records as the limit", Snapshot(metadata: #"{"1":{}}"#), small, .accepts),
            ("more metadata records than the limit", Snapshot(metadata: #"{"1":{},"2":{}}"#), small, .oversized),
            ("too many metadata records, one of them wrong", Snapshot(metadata: #"{"1":{"rating":9},"2":{}}"#), small, .oversized),
            ("playlists as an object", Snapshot(playlists: "{}"), .init(), .invalidPlaylist),
            ("playlists as null", Snapshot(playlists: "null"), .init(), .invalidPlaylist),
            ("a saved playlist that is a number", Snapshot(playlists: "[5]"), .init(), .invalidPlaylist),
            ("a saved playlist with a key of its own", Snapshot(playlists: #"[{"id":"p","name":"Plan","playlist":{},"pinned":true}]"#), .init(), .invalidPlaylist),
            ("a saved playlist without a playlist", Snapshot(playlists: #"[{"id":"p","name":"Plan"}]"#), .init(), .invalidPlaylist),
            ("a saved playlist whose playlist is null", Snapshot(playlists: "[\(Self.plan("null"))]"), .init(), .invalidPlaylist),
            ("a saved playlist without an id, which only the decoder asks for", Snapshot(playlists: #"[{"name":"Plan","playlist":{}}]"#), .init(), .undecodable),
            ("as many saved playlists as the limit", Snapshot(playlists: "[\(Self.plan("{}"))]"), small, .accepts),
            ("more saved playlists than the limit", Snapshot(playlists: "[\(Self.plan("{}", id: "p")),\(Self.plan("{}", id: "q"))]"), small, .oversized),
            ("too many saved playlists, one of them wrong", Snapshot(playlists: "[\(Self.plan(badMode, id: "p")),\(Self.plan("{}", id: "q"))]"), small, .oversized),
            ("as many wallpapers in a list as the limit", Snapshot(playlists: "[\(Self.plan(#"{"wallpaperIDs":["1","2"]}"#))]"), small, .accepts),
            ("more wallpapers in a list than the limit", Snapshot(playlists: "[\(Self.plan(#"{"wallpaperIDs":["1","2","3"]}"#))]"), small, .invalidPlaylist),
            ("an unknown key beside a bad tag", Snapshot(playlists: "[\(Self.plan(#"{"shuffle":true,"smartQuery":{"requiredTags":[""]}}"#))]"), .init(), .invalidPlaylist),
            ("an unknown key in the query beside a bad tag", Snapshot(playlists: "[\(Self.plan(#"{"smartQuery":{"mood":"calm","requiredTags":[""]}}"#))]"), .init(), .invalidPlaylist),
            ("a bad tag in the first saved playlist, a bad mode in the second", Snapshot(playlists: "[\(Self.plan(badTags, id: "p")),\(Self.plan(badMode, id: "q"))]"), .init(), .invalidMetadata),
            ("a bad mode in the first saved playlist, a bad tag in the second", Snapshot(playlists: "[\(Self.plan(badMode, id: "p")),\(Self.plan(badTags, id: "q"))]"), .init(), .invalidPlaylist),
        ]
        for row in rows {
            XCTAssertEqual(sync(row.snapshot, limits: row.limits), row.sync, row.label)
        }
    }

    /// A trim's seconds are numbers to the sync folder, never a Boolean or text.
    func testASnapshotReadsTrimSecondsStrictly() {
        let rows: [(trim: String, sync: Sync)] = [
            (#"{"startSeconds":1.5,"endSeconds":12}"#, .accepts),
            (#"{"startSeconds":0,"endSeconds":12}"#, .accepts),
            (#"{"startSeconds":true,"endSeconds":12}"#, .invalidTrim),
            (#"{"startSeconds":1.5,"endSeconds":false}"#, .invalidTrim),
            (#"{"startSeconds":"1.5","endSeconds":12}"#, .invalidTrim),
            (#"{"startSeconds":null,"endSeconds":12}"#, .invalidTrim),
            (#"{"startSeconds":1.5}"#, .invalidTrim),
            (#"{"startSeconds":1.5,"endSeconds":12,"speed":2}"#, .invalidTrim),
            (#"{"startSeconds":1.5,"endSeconds":1e300}"#, .accepts),
            (#"{"startSeconds":12,"endSeconds":1.5}"#, .invalidTrim),
        ]
        for row in rows {
            XCTAssertEqual(sync(Snapshot(videoTrims: #"{"101":\#(row.trim)}"#)), row.sync, row.trim)
        }
    }
}
