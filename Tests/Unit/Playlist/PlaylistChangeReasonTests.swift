import XCTest
@testable import WallpaperMachine

/// Whether a change that waited for its turn is still made: every reason against everything the
/// turn can find, and what the reason had to ask to know.
final class PlaylistChangeReasonTests: XCTestCase {
    /// What is true when the change gets its turn.
    private struct State: OptionSet, Hashable {
        let rawValue: Int
        /// Someone asked for a change while this one waited.
        static let askedMeanwhile = State(rawValue: 1)
        static let playing = State(rawValue: 2)
        static let outOfSight = State(rawValue: 4)
    }

    /// What a reason asks about the display.
    private enum Question {
        case playing, outOfSight
    }

    /// `asked` is what the reason asks, in the order it asks.
    private typealias Row = (reason: PlaylistChangeReason, state: State, runs: Bool, asked: [Question])

    private static let rows: [Row] = [
        // The timer's change is made while the display plays, or while it is only out of sight.
        (.timer, [], false, [.playing, .outOfSight]),
        (.timer, [.outOfSight], true, [.playing, .outOfSight]),
        (.timer, [.playing], true, [.playing]),
        (.timer, [.playing, .outOfSight], true, [.playing]),
        // Asked for meanwhile, it runs as asked for.
        (.timer, [.askedMeanwhile], true, []),
        (.timer, [.askedMeanwhile, .outOfSight], true, []),
        (.timer, [.askedMeanwhile, .playing], true, []),
        (.timer, [.askedMeanwhile, .playing, .outOfSight], true, []),
        // A change for an unlock waits until the display shows: whether it is out of sight is
        // never asked.
        (.unlock(7), [], false, [.playing]),
        (.unlock(7), [.outOfSight], false, [.playing]),
        (.unlock(7), [.playing], true, [.playing]),
        (.unlock(7), [.playing, .outOfSight], true, [.playing]),
        (.unlock(7), [.askedMeanwhile], true, []),
        (.unlock(7), [.askedMeanwhile, .outOfSight], true, []),
        (.unlock(7), [.askedMeanwhile, .playing], true, []),
        (.unlock(7), [.askedMeanwhile, .playing, .outOfSight], true, []),
        // A change someone asked for does not wait for anything, and asks nothing.
        (.requested, [], true, []),
        (.requested, [.outOfSight], true, []),
        (.requested, [.playing], true, []),
        (.requested, [.playing, .outOfSight], true, []),
        (.requested, [.askedMeanwhile], true, []),
        (.requested, [.askedMeanwhile, .outOfSight], true, []),
        (.requested, [.askedMeanwhile, .playing], true, []),
        (.requested, [.askedMeanwhile, .playing, .outOfSight], true, []),
    ]

    private static func name(_ row: Row) -> String {
        let facts = [
            row.state.contains(.askedMeanwhile) ? "asked for meanwhile" : "not asked for meanwhile",
            row.state.contains(.playing) ? "playing" : "not playing",
            row.state.contains(.outOfSight) ? "out of sight" : "not out of sight",
        ]
        return "\(row.reason), \(facts.joined(separator: ", "))"
    }

    func testEveryReasonAndStateIsMadeOrDroppedAndAsksNoMoreThanItNeeds() {
        XCTAssertEqual(Set(Self.rows.map(Self.name)).count, 3 * 8, "every row, once")
        for row in Self.rows {
            var asked: [Question] = []
            let runs = row.reason.mayRun(
                askedMeanwhile: row.state.contains(.askedMeanwhile),
                isPlaying: {
                    asked.append(.playing)
                    return row.state.contains(.playing)
                },
                isOutOfSight: {
                    asked.append(.outOfSight)
                    return row.state.contains(.outOfSight)
                })
            XCTAssertEqual(runs, row.runs, Self.name(row))
            XCTAssertEqual(asked, row.asked, "\(Self.name(row)): what it asked")
        }
    }
}
