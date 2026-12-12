import XCTest
@testable import WallpaperMachine

/// The step one evaluation takes for a display that rotates on a timer: every deadline against
/// everything the display can be doing, and whether the step had to ask if it is out of sight.
final class PlaylistRotationStepTests: XCTestCase {
    /// What is true of the display, apart from its deadline.
    private struct State: OptionSet, Hashable {
        let rawValue: Int
        static let playing = State(rawValue: 1)
        static let changeUnderWay = State(rawValue: 2)
        static let changedOutOfSight = State(rawValue: 4)
        /// What the display answers when it is asked.
        static let outOfSight = State(rawValue: 8)
    }

    private typealias Row = (due: Date?, state: State, step: PlaylistRotationStep, asks: Bool)

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let interval: TimeInterval = 30 * 60
    /// The nearest deadline that has not come.
    private static let ahead = now.addingTimeInterval(1)
    private static let wholeInterval = PlaylistRotationStep.date(now.addingTimeInterval(interval))
    private static let wait = PlaylistRotationStep.wait(until: ahead)
    private static let due = PlaylistRotationStep.dueWhilePlaying(now)

    private static let rows: [Row] = [
        // Nothing dates the next change: it is a whole interval from now, whatever the display does.
        (nil, [], wholeInterval, false),
        (nil, [.outOfSight], wholeInterval, false),
        (nil, [.changedOutOfSight], wholeInterval, false),
        (nil, [.changedOutOfSight, .outOfSight], wholeInterval, false),
        (nil, [.changeUnderWay], wholeInterval, false),
        (nil, [.changeUnderWay, .outOfSight], wholeInterval, false),
        (nil, [.changeUnderWay, .changedOutOfSight], wholeInterval, false),
        (nil, [.changeUnderWay, .changedOutOfSight, .outOfSight], wholeInterval, false),
        (nil, [.playing], wholeInterval, false),
        (nil, [.playing, .outOfSight], wholeInterval, false),
        (nil, [.playing, .changedOutOfSight], wholeInterval, false),
        (nil, [.playing, .changedOutOfSight, .outOfSight], wholeInterval, false),
        (nil, [.playing, .changeUnderWay], wholeInterval, false),
        (nil, [.playing, .changeUnderWay, .outOfSight], wholeInterval, false),
        (nil, [.playing, .changeUnderWay, .changedOutOfSight], wholeInterval, false),
        (nil, [.playing, .changeUnderWay, .changedOutOfSight, .outOfSight], wholeInterval, false),
        // The deadline is ahead: it stands, unless the display shows again after changing out of
        // sight, which starts a whole interval.
        (ahead, [], wait, false),
        (ahead, [.outOfSight], wait, false),
        (ahead, [.changedOutOfSight], wait, false),
        (ahead, [.changedOutOfSight, .outOfSight], wait, false),
        (ahead, [.changeUnderWay], wait, false),
        (ahead, [.changeUnderWay, .outOfSight], wait, false),
        (ahead, [.changeUnderWay, .changedOutOfSight], wait, false),
        (ahead, [.changeUnderWay, .changedOutOfSight, .outOfSight], wait, false),
        (ahead, [.playing], wait, false),
        (ahead, [.playing, .outOfSight], wait, false),
        (ahead, [.playing, .changedOutOfSight], wholeInterval, false),
        (ahead, [.playing, .changedOutOfSight, .outOfSight], wholeInterval, false),
        (ahead, [.playing, .changeUnderWay], wait, false),
        (ahead, [.playing, .changeUnderWay, .outOfSight], wait, false),
        (ahead, [.playing, .changeUnderWay, .changedOutOfSight], wholeInterval, false),
        (ahead, [.playing, .changeUnderWay, .changedOutOfSight, .outOfSight], wholeInterval, false),
        // The deadline has come. A display that does not play is asked whether it is only out of
        // sight, unless it changed out of sight already.
        (now, [], .waitForDisplay, true),
        (now, [.outOfSight], .dueOutOfSight, true),
        (now, [.changedOutOfSight], .waitForDisplay, false),
        (now, [.changedOutOfSight, .outOfSight], .waitForDisplay, false),
        (now, [.changeUnderWay], .changeUnderWay, false),
        (now, [.changeUnderWay, .outOfSight], .changeUnderWay, false),
        (now, [.changeUnderWay, .changedOutOfSight], .changeUnderWay, false),
        (now, [.changeUnderWay, .changedOutOfSight, .outOfSight], .changeUnderWay, false),
        (now, [.playing], due, false),
        (now, [.playing, .outOfSight], due, false),
        (now, [.playing, .changedOutOfSight], wholeInterval, false),
        (now, [.playing, .changedOutOfSight, .outOfSight], wholeInterval, false),
        (now, [.playing, .changeUnderWay], .changeUnderWay, false),
        (now, [.playing, .changeUnderWay, .outOfSight], .changeUnderWay, false),
        (now, [.playing, .changeUnderWay, .changedOutOfSight], wholeInterval, false),
        (now, [.playing, .changeUnderWay, .changedOutOfSight, .outOfSight], wholeInterval, false),
    ]

    private static func facts(due: Date?, state: State = [.playing]) -> PlaylistRotationStep.Facts {
        PlaylistRotationStep.Facts(
            now: now, interval: interval, due: due, playing: state.contains(.playing),
            changeUnderWay: state.contains(.changeUnderWay), changedOutOfSight: state.contains(.changedOutOfSight))
    }

    private static func name(_ row: Row) -> String {
        let deadline = row.due.map { $0 > now ? "deadline ahead" : "deadline reached" } ?? "no deadline"
        let facts = [
            row.state.contains(.playing) ? "playing" : "not playing",
            row.state.contains(.changeUnderWay) ? "a change under way" : "no change under way",
            row.state.contains(.changedOutOfSight) ? "changed out of sight" : "not changed out of sight",
            row.state.contains(.outOfSight) ? "out of sight" : "not out of sight",
        ]
        return "\(deadline), \(facts.joined(separator: ", "))"
    }

    func testEveryDeadlineAndStateGivesItsStepAndAsksOnlyWhenTheAnswerDecides() {
        XCTAssertEqual(Set(Self.rows.map(Self.name)).count, 3 * 16, "every row, once")
        for row in Self.rows {
            var asked = 0
            let step = PlaylistRotationStep.classify(Self.facts(due: row.due, state: row.state)) {
                asked += 1
                return row.state.contains(.outOfSight)
            }
            XCTAssertEqual(step, row.step, Self.name(row))
            XCTAssertEqual(asked, row.asks ? 1 : 0, "\(Self.name(row)): asked whether it is out of sight")
        }
    }

    /// A deadline is due from the moment it is reached, however long ago that was, and one that
    /// is ahead stands however far off it is.
    func testADeadlineIsDueFromTheMomentItIsReached() {
        let longAgo = Self.now.addingTimeInterval(-7 * 24 * 60 * 60)
        let farOff = Self.now.addingTimeInterval(7 * 24 * 60 * 60)
        XCTAssertEqual(PlaylistRotationStep.classify(Self.facts(due: longAgo)) { false }, .dueWhilePlaying(longAgo))
        XCTAssertEqual(PlaylistRotationStep.classify(Self.facts(due: farOff)) { false }, .wait(until: farOff))
    }

    /// The whole interval is the playlist's own, counted from now.
    func testTheNextChangeIsDatedThePlaylistsIntervalFromNow() {
        var facts = Self.facts(due: nil)
        facts.interval = 60
        XCTAssertEqual(PlaylistRotationStep.classify(facts) { false }, .date(Self.now.addingTimeInterval(60)))
    }
}
