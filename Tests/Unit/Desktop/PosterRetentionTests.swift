import XCTest
@testable import WallpaperMachine

/// Which posters can go, for every combination of how the census saw their display, which of
/// them something still shows and whether the two oldest were written in the same second.
final class PosterRetentionTests: XCTestCase {
    /// Display 1's three posters and a legacy one that names no display. The middle poster's name
    /// sorts after the oldest's, so when the two were written in the same second the middle one
    /// counts as older.
    private enum Poster: String, CaseIterable {
        case newest = "poster-1", middle = "poster-3", oldest = "poster-2", legacy = "legacy.png"
    }

    /// How the census saw display 1.
    private enum Sight {
        case seenWhole, notSeenWhole, notLookedAt

        var targeted: Set<String> { self == .notLookedAt ? [] : ["1"] }
        var incomplete: Set<String> { self == .notSeenWhole ? ["1"] : [] }
    }

    private static let posters: [String: String?] = [
        Poster.newest.rawValue: "1", Poster.middle.rawValue: "1", Poster.oldest.rawValue: "1", Poster.legacy.rawValue: nil,
    ]

    /// Two kept past the newest, so the oldest goes from a display not seen whole unless something shows it.
    private static let keep = 2

    private static let rows: [(sight: Sight, referenced: Set<Poster>, sameSecond: Bool, obsolete: Set<Poster>,
                               asked: Set<Poster>)] = [
        (.seenWhole, [], false, [.newest, .middle, .oldest], []),
        (.seenWhole, [], true, [.newest, .middle, .oldest], []),
        (.seenWhole, [.newest], false, [.middle, .oldest], []),
        (.seenWhole, [.newest], true, [.middle, .oldest], []),
        (.seenWhole, [.middle], false, [.newest, .oldest], []),
        (.seenWhole, [.middle], true, [.newest, .oldest], []),
        (.seenWhole, [.oldest], false, [.newest, .middle], []),
        (.seenWhole, [.oldest], true, [.newest, .middle], []),
        (.seenWhole, [.newest, .middle], false, [.oldest], []),
        (.seenWhole, [.newest, .middle], true, [.oldest], []),
        (.seenWhole, [.newest, .oldest], false, [.middle], []),
        (.seenWhole, [.newest, .oldest], true, [.middle], []),
        (.seenWhole, [.middle, .oldest], false, [.newest], []),
        (.seenWhole, [.middle, .oldest], true, [.newest], []),
        (.seenWhole, [.newest, .middle, .oldest], false, [], []),
        (.seenWhole, [.newest, .middle, .oldest], true, [], []),
        (.notSeenWhole, [], false, [.oldest], [.newest, .middle, .oldest]),
        (.notSeenWhole, [], true, [.middle], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest], false, [.oldest], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest], true, [.middle], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.middle], false, [.oldest], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.middle], true, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.oldest], false, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.oldest], true, [.middle], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest, .middle], false, [.oldest], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest, .middle], true, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest, .oldest], false, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest, .oldest], true, [.middle], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.middle, .oldest], false, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.middle, .oldest], true, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest, .middle, .oldest], false, [], [.newest, .middle, .oldest]),
        (.notSeenWhole, [.newest, .middle, .oldest], true, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [], false, [.oldest], [.newest, .middle, .oldest]),
        (.notLookedAt, [], true, [.middle], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest], false, [.oldest], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest], true, [.middle], [.newest, .middle, .oldest]),
        (.notLookedAt, [.middle], false, [.oldest], [.newest, .middle, .oldest]),
        (.notLookedAt, [.middle], true, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.oldest], false, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.oldest], true, [.middle], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest, .middle], false, [.oldest], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest, .middle], true, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest, .oldest], false, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest, .oldest], true, [.middle], [.newest, .middle, .oldest]),
        (.notLookedAt, [.middle, .oldest], false, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.middle, .oldest], true, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest, .middle, .oldest], false, [], [.newest, .middle, .oldest]),
        (.notLookedAt, [.newest, .middle, .oldest], true, [], [.newest, .middle, .oldest]),
    ]

    func testEveryCombinationDeletesOnlyThePostersNoDesktopCanStillShow() {
        for row in Self.rows {
            let name = "\(row.sight), referenced \(row.referenced.map(\.rawValue).sorted()), same second \(row.sameSecond)"
            let facts = PosterRetention.Facts(posters: Self.posters, keep: Self.keep, targeted: row.sight.targeted,
                                              incomplete: row.sight.incomplete,
                                              referenced: Set(row.referenced.map(\.rawValue)))
            var asked: [String] = []
            let obsolete = PosterRetention.obsolete(facts) { poster in
                asked.append(poster)
                let seconds: [String: Double] = [
                    Poster.newest.rawValue: 3, Poster.middle.rawValue: row.sameSecond ? 1 : 2, Poster.oldest.rawValue: 1,
                ]
                return Date(timeIntervalSince1970: seconds[poster] ?? 0)
            }
            XCTAssertEqual(obsolete.sorted(), row.obsolete.map(\.rawValue).sorted(), name)
            XCTAssertEqual(asked.sorted(), row.asked.map(\.rawValue).sorted(), "\(name): dates asked")
        }
    }
}
