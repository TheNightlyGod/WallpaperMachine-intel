import Foundation
@testable import WallpaperMachine

/// Rows the store's tests and the playlist's own tests both read, so what an edit restarts and
/// what a deleted wallpaper leaves behind are written down once.
enum DisplayPlaylistFixtures {
    /// A shuffled rotation over the whole library: it has a deadline and a round to lose.
    static func rotation(_ edit: (inout DisplayPlaylist) -> Void = { _ in }) -> DisplayPlaylist {
        var playlist = DisplayPlaylist()
        playlist.mode = .rotate
        playlist.order = .shuffle
        edit(&playlist)
        return playlist
    }

    /// One edit of one stored field of `DisplayPlaylist`, and what it restarts.
    struct FieldEdit {
        let field: String
        /// What tells this row from another of the same field.
        var note = ""
        /// What the playlist is before the edit, on top of `rotation()`.
        var before: (inout DisplayPlaylist) -> Void = { _ in }
        let edit: (inout DisplayPlaylist) -> Void
        var restartsDeadline = false
        var restartsRound = false

        var name: String { note.isEmpty ? field : "\(field), \(note)" }
        var playlistBefore: DisplayPlaylist { DisplayPlaylistFixtures.rotation(before) }
        var playlistAfter: DisplayPlaylist {
            var playlist = playlistBefore
            edit(&playlist)
            return playlist
        }
    }

    /// Every stored field of `DisplayPlaylist`, edited alone.
    static let fieldEdits: [FieldEdit] = [
        FieldEdit(field: "mode", note: "to day and night", edit: { $0.mode = .dayNight },
                  restartsDeadline: true, restartsRound: true),
        FieldEdit(field: "mode", note: "to off", edit: { $0.mode = .off }, restartsDeadline: true, restartsRound: true),
        FieldEdit(field: "source", edit: { $0.source = .favorites }, restartsRound: true),
        FieldEdit(field: "source", note: "to smart", edit: { $0.source = .smart }, restartsRound: true),
        FieldEdit(field: "order", edit: { $0.order = .sequential }, restartsRound: true),
        FieldEdit(field: "trigger", edit: { $0.trigger = .unlock }, restartsDeadline: true),
        FieldEdit(field: "interval", edit: { $0.interval = 60 }, restartsDeadline: true),
        FieldEdit(field: "waitsForClipEnd", edit: { $0.waitsForClipEnd = true }),
        FieldEdit(field: "skipRecentDays", edit: { $0.skipRecentDays = 7 }),
        FieldEdit(field: "preferHigherRated", edit: { $0.preferHigherRated = true }),
        FieldEdit(field: "smartQuery", note: "on a playlist that is not smart",
                  edit: { $0.smartQuery = SmartPlaylistQuery(requiredTags: ["Calm"]) }),
        FieldEdit(field: "smartQuery", note: "on a smart playlist",
                  before: { $0.source = .smart; $0.smartQuery = SmartPlaylistQuery(requiredTags: ["Calm"]) },
                  edit: { $0.smartQuery = SmartPlaylistQuery(requiredTags: ["Lively"]) }, restartsRound: true),
        FieldEdit(field: "smartQuery", note: "written out as the empty query a smart playlist already had",
                  before: { $0.source = .smart }, edit: { $0.smartQuery = SmartPlaylistQuery() }),
        FieldEdit(field: "wallpaperIDs", edit: { $0.wallpaperIDs = ["a", "b"] }),
        FieldEdit(field: "collectionID", edit: { $0.collectionID = "collection" }, restartsRound: true),
        FieldEdit(field: "planID", edit: { $0.planID = "plan" }),
        FieldEdit(field: "dayWallpaperID", edit: { $0.dayWallpaperID = "a" }),
        FieldEdit(field: "nightWallpaperID", edit: { $0.nightWallpaperID = "b" }),
        FieldEdit(field: "dayStart", edit: { $0.dayStart = 8 * 60 }, restartsDeadline: true),
        FieldEdit(field: "nightStart", edit: { $0.nightStart = 20 * 60 }, restartsDeadline: true),
    ]

    /// A playlist that may name the wallpaper "gone", and what is left of it once "gone" is deleted.
    struct Removal {
        let name: String
        let playlist: DisplayPlaylist
        let kept: DisplayPlaylist
    }

    static let removals: [Removal] = [
        Removal(name: "a list entry",
                playlist: rotation { $0.source = .list; $0.wallpaperIDs = ["a", "gone", "b"] },
                kept: rotation { $0.source = .list; $0.wallpaperIDs = ["a", "b"] }),
        Removal(name: "the day choice",
                playlist: rotation { $0.mode = .dayNight; $0.dayWallpaperID = "gone"; $0.nightWallpaperID = "b" },
                kept: rotation { $0.mode = .dayNight; $0.nightWallpaperID = "b" }),
        Removal(name: "the night choice",
                playlist: rotation { $0.mode = .dayNight; $0.dayWallpaperID = "a"; $0.nightWallpaperID = "gone" },
                kept: rotation { $0.mode = .dayNight; $0.dayWallpaperID = "a" }),
        Removal(name: "the list and both choices",
                playlist: rotation { $0.wallpaperIDs = ["gone"]; $0.dayWallpaperID = "gone"; $0.nightWallpaperID = "gone" },
                kept: rotation()),
        Removal(name: "nothing that is gone",
                playlist: rotation { $0.wallpaperIDs = ["a"]; $0.dayWallpaperID = "a"; $0.nightWallpaperID = "b" },
                kept: rotation { $0.wallpaperIDs = ["a"]; $0.dayWallpaperID = "a"; $0.nightWallpaperID = "b" }),
    ]
}
