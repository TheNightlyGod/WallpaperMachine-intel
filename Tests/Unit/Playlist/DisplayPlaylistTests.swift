import XCTest
@testable import WallpaperMachine

/// What an edit of a playlist restarts and what deleting wallpapers leaves of it, asked of the
/// playlist itself: the rows `PlaylistStoreTests` follows through the store.
final class DisplayPlaylistTests: XCTestCase {
    func testAnEditRestartsTheWaitOnlyForAFieldTheWaitDependsOn() {
        for row in DisplayPlaylistFixtures.fieldEdits {
            XCTAssertEqual(
                row.playlistAfter.restartsDeadline(from: row.playlistBefore), row.restartsDeadline, row.name)
        }
    }

    func testAnEditRestartsTheRoundOnlyForAFieldTheRoundDependsOn() {
        for row in DisplayPlaylistFixtures.fieldEdits {
            XCTAssertEqual(row.playlistAfter.restartsRound(from: row.playlistBefore), row.restartsRound, row.name)
        }
    }

    /// An edit of several fields restarts what any one of them restarts, and an edit that changes
    /// nothing restarts nothing.
    func testAnEditOfSeveralFieldsRestartsWhatAnyOfThemRestarts() {
        let before = DisplayPlaylistFixtures.rotation()
        var after = before
        XCTAssertEqual([after.restartsDeadline(from: before), after.restartsRound(from: before)], [false, false])
        after.waitsForClipEnd = true
        after.wallpaperIDs = ["a"]
        XCTAssertEqual([after.restartsDeadline(from: before), after.restartsRound(from: before)], [false, false])
        after.interval = 60
        XCTAssertEqual([after.restartsDeadline(from: before), after.restartsRound(from: before)], [true, false])
        after.order = .sequential
        XCTAssertEqual([after.restartsDeadline(from: before), after.restartsRound(from: before)], [true, true])
    }

    func testRemovingDropsTheWallpapersFromTheListAndTheDayAndNightChoice() {
        for removal in DisplayPlaylistFixtures.removals {
            XCTAssertEqual(removal.playlist.removing(["gone"]), removal.kept, removal.name)
        }
    }

    /// Several wallpapers go at once, every entry of each goes, and removing what the playlist does
    /// not name leaves it as it was.
    func testRemovingSeveralWallpapersOrNoneOfThem() {
        let playlist = DisplayPlaylistFixtures.rotation {
            $0.wallpaperIDs = ["a", "b", "a", "c"]
            $0.dayWallpaperID = "a"
            $0.nightWallpaperID = "c"
        }
        XCTAssertEqual(playlist.removing(["a", "c"]), DisplayPlaylistFixtures.rotation { $0.wallpaperIDs = ["b"] })
        XCTAssertEqual(playlist.removing(["gone"]), playlist)
        XCTAssertEqual(playlist.removing([]), playlist)
    }
}
