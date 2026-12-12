import XCTest
@testable import WallpaperMachine

/// What each display goes back to when one of its desktops has no picture of its own.
final class OriginalFallbacksTests: XCTestCase {
    /// What there is for displays 1 and 2, each with one listed desktop, `a`: a picture that
    /// desktop shows, one its display shows through the public API, an original the journal holds
    /// for it, and an original of the legacy journal, which names no display.
    private struct Facts: OptionSet {
        let rawValue: Int
        static let desktop1 = Facts(rawValue: 1)
        static let visible1 = Facts(rawValue: 2)
        static let journal1 = Facts(rawValue: 4)
        static let desktop2 = Facts(rawValue: 8)
        static let visible2 = Facts(rawValue: 16)
        static let journal2 = Facts(rawValue: 32)
        static let legacy = Facts(rawValue: 64)
    }

    /// Every combination, with what displays 1 and 2 go back to and the desktops asked, in order:
    /// `1a` is display 1's listed desktop and `1` the desktop its public API shows.
    private static let rows: [(facts: Facts, one: String?, two: String?, asked: [String])] = [
        ([], nil, nil, ["1a", "2a", "1", "2"]),
        ([.desktop1], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.visible1], "1 visible", "1 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.journal1], "1 journal", "1 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.visible1, .journal1], "1 visible", "1 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.desktop2], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible2], "2 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .visible2], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .visible2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.journal1, .visible2], "1 journal", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .visible2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .visible2], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .visible2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.desktop2, .visible2], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .visible2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .visible2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .visible2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .visible2], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .visible2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .visible2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .visible2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal2], "2 journal", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal2], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.visible1, .journal2], "1 visible", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal2], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.journal1, .journal2], "1 journal", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .journal2], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .journal2], "1 visible", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .journal2], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.desktop2, .journal2], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .journal2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .journal2], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .journal2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible2, .journal2], "2 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible2, .journal2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .visible2, .journal2], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .visible2, .journal2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.journal1, .visible2, .journal2], "1 journal", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .visible2, .journal2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .visible2, .journal2], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .visible2, .journal2], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.desktop2, .visible2, .journal2], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .visible2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .visible2, .journal2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .visible2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .visible2, .journal2], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .visible2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .visible2, .journal2], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .visible2, .journal2], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.legacy], "legacy", "legacy", ["1a", "2a", "1", "2"]),
        ([.desktop1, .legacy], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.visible1, .legacy], "1 visible", "1 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .legacy], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.journal1, .legacy], "1 journal", "1 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .legacy], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .legacy], "1 visible", "1 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .legacy], "1 desktop", "1 desktop", ["1a", "2a", "2"]),
        ([.desktop2, .legacy], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .legacy], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible2, .legacy], "2 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .visible2, .legacy], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .visible2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.journal1, .visible2, .legacy], "1 journal", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .visible2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .visible2, .legacy], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .visible2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.desktop2, .visible2, .legacy], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .visible2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .visible2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .visible2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .visible2, .legacy], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .visible2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .visible2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .visible2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal2, .legacy], "2 journal", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal2, .legacy], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.visible1, .journal2, .legacy], "1 visible", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal2, .legacy], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.journal1, .journal2, .legacy], "1 journal", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .journal2, .legacy], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .journal2, .legacy], "1 visible", "2 journal", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .journal2, .legacy], "1 desktop", "2 journal", ["1a", "2a", "2"]),
        ([.desktop2, .journal2, .legacy], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .journal2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .journal2, .legacy], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .journal2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible2, .journal2, .legacy], "2 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible2, .journal2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .visible2, .journal2, .legacy], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .visible2, .journal2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.journal1, .visible2, .journal2, .legacy], "1 journal", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .journal1, .visible2, .journal2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.visible1, .journal1, .visible2, .journal2, .legacy], "1 visible", "2 visible", ["1a", "2a", "1", "2"]),
        ([.desktop1, .visible1, .journal1, .visible2, .journal2, .legacy], "1 desktop", "2 visible", ["1a", "2a", "2"]),
        ([.desktop2, .visible2, .journal2, .legacy], "2 desktop", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .desktop2, .visible2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .desktop2, .visible2, .journal2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .desktop2, .visible2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.journal1, .desktop2, .visible2, .journal2, .legacy], "1 journal", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .journal1, .desktop2, .visible2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
        ([.visible1, .journal1, .desktop2, .visible2, .journal2, .legacy], "1 visible", "2 desktop", ["1a", "2a", "1"]),
        ([.desktop1, .visible1, .journal1, .desktop2, .visible2, .journal2, .legacy], "1 desktop", "2 desktop", ["1a", "2a"]),
    ]

    private static func picture(_ label: String) -> DesktopPicture {
        DesktopPicture(url: URL(fileURLWithPath: "/Users/Shared/Wallpapers/\(label).heic"), scaling: 0, allowClipping: false, fill: [])
    }

    private static func label(_ picture: DesktopPicture?) -> String? {
        picture?.url.deletingPathExtension().lastPathComponent
    }

    private static func label(_ target: DesktopPictureTarget) -> String { target.display + (target.space ?? "") }

    func testEveryCombinationGoesBackToTheFirstPictureFound() {
        let targets = [DesktopPictureTarget(display: "1", space: "a"), DesktopPictureTarget(display: "2", space: "a")]
        for row in Self.rows {
            let shows: [String: String] = [
                "1a": row.facts.contains(.desktop1) ? "1 desktop" : nil, "1": row.facts.contains(.visible1) ? "1 visible" : nil,
                "2a": row.facts.contains(.desktop2) ? "2 desktop" : nil, "2": row.facts.contains(.visible2) ? "2 visible" : nil,
            ].compactMapValues { $0 }
            let held: [(present: Bool, display: String?, label: String)] = [
                (row.facts.contains(.journal1), "1", "1 journal"), (row.facts.contains(.journal2), "2", "2 journal"),
                (row.facts.contains(.legacy), nil, "legacy"),
            ]
            let journaled: [(display: String?, original: DesktopPicture)] = held.filter { $0.present }
                .map { ($0.display, Self.picture($0.label)) }
            var asked: [String] = []
            let originals = OriginalFallbacks.resolve(targets: targets, journaled: journaled) { target in
                asked.append(Self.label(target))
                return shows[Self.label(target)].map(Self.picture)
            }
            let name = "\(row.facts.rawValue)"
            XCTAssertEqual(Self.label(originals["1"]), row.one, "\(name): display 1")
            XCTAssertEqual(Self.label(originals["2"]), row.two, "\(name): display 2")
            XCTAssertEqual(asked, row.asked, "\(name): asked")
        }
    }

    /// Displays where more than one picture qualifies, or that only the public API lists.
    private static let ties: [(name: String, listed: [DesktopPictureTarget], shows: [String: String],
                               journaled: [(display: String?, label: String)], back: [String: String], asked: [String])] = [
        ("the first listed desktop with a picture wins and the next is not asked",
         [DesktopPictureTarget(display: "1", space: "a"), DesktopPictureTarget(display: "1", space: "b")],
         ["1a": "first", "1b": "second"], [], ["1": "first"], ["1a"]),
        ("a desktop with nothing to give back leaves it to the next one listed",
         [DesktopPictureTarget(display: "1", space: "a"), DesktopPictureTarget(display: "1", space: "b")],
         ["1b": "second"], [], ["1": "second"], ["1a", "1b"]),
        ("the first original the journal holds for a display wins",
         [DesktopPictureTarget(display: "1", space: "a")], [:], [("1", "first"), ("1", "second")],
         ["1": "first"], ["1a", "1"]),
        ("the first display in display order with a picture gives it to those without, whatever the listing",
         [DesktopPictureTarget(display: "3", space: "a"), DesktopPictureTarget(display: "2", space: "a"),
          DesktopPictureTarget(display: "1", space: "a")],
         ["3a": "three", "2a": "two"], [], ["1": "two", "2": "two", "3": "three"], ["3a", "2a", "1a", "1"]),
        ("with nothing anywhere, every display gets the journal's first original of all",
         [DesktopPictureTarget(display: "1", space: "a"), DesktopPictureTarget(display: "2", space: "a")],
         [:], [("9", "display 9's"), (nil, "legacy")], ["1": "display 9's", "2": "display 9's"], ["1a", "2a", "1", "2"]),
        ("a display listed only through the public API is asked twice",
         [DesktopPictureTarget(display: "1", space: nil)], [:], [], [:], ["1", "1"]),
    ]

    func testWhenSeveralPicturesQualifyTheFirstInOrderWins() {
        for row in Self.ties {
            var asked: [String] = []
            let originals = OriginalFallbacks.resolve(
                targets: row.listed, journaled: row.journaled.map { ($0.display, Self.picture($0.label)) }
            ) { target in
                asked.append(Self.label(target))
                return row.shows[Self.label(target)].map(Self.picture)
            }
            XCTAssertEqual(originals.compactMapValues { Self.label($0) }, row.back, row.name)
            XCTAssertEqual(asked, row.asked, "\(row.name): asked")
        }
    }
}
