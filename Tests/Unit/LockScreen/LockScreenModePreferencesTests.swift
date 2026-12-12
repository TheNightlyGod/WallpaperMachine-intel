import Foundation
import XCTest

@testable import WallpaperMachine

/// What one mode's preferences read from its defaults keys and write to them.
final class LockScreenModePreferencesTests: XCTestCase {
  private let keys = LockScreenModePreferences.Keys(
    requested: "requested", sources: "sources", wallpaperID: "wallpaper")
  private var defaults: UserDefaults!
  private var preferences: LockScreenModePreferences!

  override func setUpWithError() throws {
    defaults = try TemporaryDefaults.make(for: self).defaults
    preferences = LockScreenModePreferences(defaults: defaults, keys: keys)
  }

  /// The sources come from the JSON when it decodes, else from the older key's wallpaper, shown on
  /// all displays, else there are none; reading them writes nothing back.
  func testSourcesComeFromTheJSONElseTheOlderWallpaperKey() throws {
    let stored = LockScreenModeSources(
      allDisplays: .playlist("p1"), usesPerDisplay: true, perDisplay: ["UUID-A": .wallpaper("w2")])
    let rows: [(name: String, json: Data?, wallpaperID: String?, sources: LockScreenModeSources)] = [
      ("the JSON over the older key", try JSONEncoder().encode(stored), "w1", stored),
      ("the older key", nil, "w1", LockScreenModeSources(allDisplays: .wallpaper("w1"))),
      ("an empty older key", nil, "", LockScreenModeSources()),
      ("JSON that does not decode", Data(#"{"extra":true}"#.utf8), "w1",
        LockScreenModeSources(allDisplays: .wallpaper("w1"))),
      ("nothing", nil, nil, LockScreenModeSources()),
    ]
    for row in rows {
      defaults.set(row.json, forKey: keys.sources)
      defaults.set(row.wallpaperID, forKey: keys.wallpaperID)
      XCTAssertEqual(preferences.sources, row.sources, row.name)
      XCTAssertEqual(defaults.data(forKey: keys.sources), row.json, row.name)
      XCTAssertEqual(defaults.string(forKey: keys.wallpaperID), row.wallpaperID, row.name)
    }
  }

  /// Storing sources writes the JSON and the wallpaper they show on all displays under the older
  /// key, removing an older wallpaper when they show none; removing takes both keys. Neither
  /// touches the switch.
  func testSourcesAreStoredAndRemovedInPairs() throws {
    let rows: [(name: String, sources: LockScreenModeSources, wallpaperID: String?)] = [
      ("a wallpaper for all displays", LockScreenModeSources(allDisplays: .wallpaper("w1")), "w1"),
      ("a playlist for all displays", LockScreenModeSources(allDisplays: .playlist("p1")), nil),
      ("sources per display beside a wallpaper for all",
        LockScreenModeSources(
          allDisplays: .wallpaper("w1"), usesPerDisplay: true, perDisplay: ["UUID-A": .playlist("p1")]),
        "w1"),
      ("the desktop's", LockScreenModeSources(), nil),
    ]
    for row in rows {
      defaults.set("stale", forKey: keys.wallpaperID)
      preferences.store(row.sources)
      XCTAssertEqual(try defaults.data(forKey: keys.sources).map(LockScreenModeSources.decode), row.sources, row.name)
      XCTAssertEqual(defaults.string(forKey: keys.wallpaperID), row.wallpaperID, row.name)
      XCTAssertEqual(preferences.sources, row.sources, row.name)
      preferences.removeSources()
      XCTAssertNil(defaults.object(forKey: keys.sources), row.name)
      XCTAssertNil(defaults.object(forKey: keys.wallpaperID), row.name)
    }
    XCTAssertNil(defaults.object(forKey: keys.requested))
  }

  /// The switch is written off at once, every time, and on only when it is not on yet: a switch the
  /// defaults already read as on, or as off, in a form of their own shows whether it was written.
  func testTheSwitchIsWrittenOffAtOnceAndOnOnlyWhenItIsOff() {
    XCTAssertFalse(preferences.isKeptOn)
    preferences.keepOn()
    XCTAssertEqual(defaults.object(forKey: keys.requested) as? Bool, true)
    defaults.set("YES", forKey: keys.requested)
    XCTAssertTrue(preferences.isKeptOn)
    preferences.keepOn()
    XCTAssertEqual(defaults.object(forKey: keys.requested) as? String, "YES")
    preferences.switchOff()
    XCTAssertEqual(defaults.object(forKey: keys.requested) as? Bool, false)
    defaults.set("NO", forKey: keys.requested)
    XCTAssertFalse(preferences.isKeptOn)
    preferences.switchOff()
    XCTAssertEqual(defaults.object(forKey: keys.requested) as? Bool, false)
  }
}
