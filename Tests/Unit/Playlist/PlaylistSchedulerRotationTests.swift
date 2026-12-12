import XCTest
@testable import WallpaperMachine

/// What one evaluation does for a display that rotates on a timer, and whether a change that
/// waited for its turn is still made: through the real scheduler, with a clock, a timer and a
/// command slot the test holds.
@MainActor
final class PlaylistSchedulerRotationTests: XCTestCase {
    private var store: PlaylistStore!
    private var collections: WallpaperCollectionStore!
    private var metadata: WallpaperMetadataStore!
    private var displays = ["primary"]
    private var shown: [String: String] = [:]
    private var playing = true
    /// Paused only because nobody can see the display.
    private var outOfSight = false
    /// How many times the scheduler asked whether a display is out of sight.
    private var outOfSightQuestions = 0
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    /// The displays a change was started for, one entry for each time the command slot was asked.
    private var started: [String] = []
    private var applied: [String] = []
    /// The displays whose change had its turn and came back from the command slot, whatever came
    /// of it.
    private var finished: [String] = []
    /// The command slot: a change waits here for its turn until the gate is open.
    private var slot = AsyncGate()
    private var timer = ManualSleeper()

    override func setUpWithError() throws {
        try super.setUpWithError()
        try reset()
    }

    override func tearDown() {
        slot.open()
        store = nil
        collections = nil
        metadata = nil
        super.tearDown()
    }

    /// A store nothing has touched, a display that plays "a", and a command slot that is free.
    private func reset() throws {
        let defaults = try TemporaryDefaults.make(for: self).defaults
        store = PlaylistStore(defaults: defaults, now: { self.clock })
        collections = WallpaperCollectionStore(defaults: defaults)
        metadata = WallpaperMetadataStore(defaults: defaults)
        displays = ["primary"]
        shown = ["primary": "a", "second": "a"]
        playing = true
        outOfSight = false
        outOfSightQuestions = 0
        started = []
        applied = []
        finished = []
        slot = AsyncGate()
        slot.open()
        timer = ManualSleeper()
    }

    private func makeScheduler() -> PlaylistScheduler {
        let timer = self.timer
        return PlaylistScheduler(
            store: store, collections: collections, displays: { self.displays }, library: { ["a", "b", "c"] },
            favorites: { [] }, current: { self.shown[$0] }, isRunning: { _ in self.playing },
            isUnseen: { _ in
                self.outOfSightQuestions += 1
                return self.outOfSight
            },
            activate: { display, choose in
                self.started.append(display)
                await self.slot.wait()
                defer { self.finished.append(display) }
                guard let id = choose() else { return nil }
                self.shown[display] = id
                self.applied.append(id)
                return id
            },
            now: { self.clock }, center: .default, sleep: { try await timer.sleep(.seconds($0)) },
            metadata: metadata,
            libraryURL: FileManager.default.temporaryDirectory.appendingPathComponent("unused-scheduler-lib"),
            pausePlayback: {})
    }

    /// A rotation every 30 minutes on "primary", started.
    private func startRotation() -> PlaylistScheduler {
        store.update("primary") { $0.mode = .rotate; $0.interval = 30 }
        let scheduler = makeScheduler()
        scheduler.start()
        return scheduler
    }

    /// Gives a change the scheduler should not have started the turns on the main actor it would
    /// need to show itself, before a test asserts that none did. What a test expects to happen, it
    /// waits for with `waitUntil` instead.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Waits, five seconds at most, until `condition` holds. A change runs in a task of its own and
    /// the timer sleeps off the main actor, so the test waits for what they leave behind rather
    /// than for a number of turns. A change is waited for by how many got at least that far and
    /// counted exactly by the assertions after, so a change made twice fails on the assertion that
    /// says so, not on the wait. A failure is reported on the caller's `line` in this file.
    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Still waiting after five seconds: \(what)", line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Waits for the scheduler's timer to be `pending` sleeps deep.
    private func waitForTimer(pending: Int, line: UInt = #line) async throws {
        try await waitUntil("the timer is \(pending) sleeps deep", line: line) { timer.pendingCount == pending }
    }

    // MARK: One evaluation of a timed rotation

    /// Two displays are due in one evaluation. The first shows again after changing out of sight,
    /// so it is dated a whole interval instead of changing; writing that date posts the store's
    /// notification, which evaluates the second before the pass gets to it. The pass must then
    /// find the second's change under way rather than start it again.
    func testADeadlineWrittenForOneDisplayDoesNotMakeAnotherChangeTwiceInOnePass() async throws {
        displays = ["primary", "second"]
        store.update("primary") { $0.mode = .rotate; $0.interval = 5 }
        store.update("second") { $0.mode = .rotate; $0.interval = 30 }
        let scheduler = makeScheduler()
        scheduler.start()
        defer { scheduler.stop() }
        playing = false
        outOfSight = true
        clock.addTimeInterval(5 * 60)
        scheduler.evaluate()
        try await waitUntil("the first display's change has its turn") { finished.count >= 1 }
        XCTAssertEqual(started, ["primary"], "the first display changes behind the windows")

        clock.addTimeInterval(25 * 60)
        playing = true
        outOfSight = false
        started = []
        scheduler.evaluate()
        try await waitUntil("the second display's change has its turn") { finished.count >= 2 }
        XCTAssertEqual(started, ["second"], "one change for the display that is due, in the pass that dated the other")
        XCTAssertEqual(shown, ["primary": "b", "second": "b"])
        XCTAssertEqual(store.nextChange["primary"], clock.addingTimeInterval(5 * 60))
        XCTAssertEqual(store.nextChange["second"], clock.addingTimeInterval(30 * 60))
    }

    /// A relaunch finds one display that was never dated and one whose change fell due while the
    /// app was closed. Dating the first posts the store's notification, which evaluates the second
    /// before the pass gets to it; the pass then finds that change under way.
    func testADisplayDatedForTheFirstTimeDoesNotMakeAnotherChangeTwice() async throws {
        displays = ["primary", "second"]
        for display in displays { store.update(display) { $0.mode = .rotate; $0.interval = 30 } }
        store.schedule("second", at: clock.addingTimeInterval(-60))
        let scheduler = makeScheduler()
        scheduler.start()
        defer { scheduler.stop() }
        try await waitUntil("the change that fell due has its turn") { finished.count >= 1 }
        XCTAssertEqual(started, ["second"], "one change for the display that was due, none for the one just dated")
        XCTAssertEqual(shown, ["primary": "a", "second": "b"])
        XCTAssertEqual(store.nextChange["primary"], clock.addingTimeInterval(30 * 60))
        XCTAssertEqual(store.nextChange["second"], clock.addingTimeInterval(30 * 60))
    }

    /// A display that cannot play is dated all the same, and the timer waits for that date.
    func testADisplayWithoutADateGetsOneAnIntervalAwayEvenWhileItCannotPlay() async throws {
        playing = false
        let scheduler = startRotation()
        defer { scheduler.stop() }
        try await waitForTimer(pending: 1)
        XCTAssertEqual(store.nextChange["primary"], clock.addingTimeInterval(30 * 60))
        XCTAssertEqual(timer.requested, [.seconds(30 * 60)])
        XCTAssertTrue(started.isEmpty)
    }

    /// A deadline kept from before the launch stands: it is not restarted, nothing changes before
    /// it, and the timer waits for what is left of it.
    func testADeadlineStillAheadStandsAndTheTimerWaitsForIt() async throws {
        store.update("primary") { $0.mode = .rotate; $0.interval = 30 }
        let due = clock.addingTimeInterval(12 * 60)
        store.schedule("primary", at: due)
        let scheduler = makeScheduler()
        scheduler.start()
        defer { scheduler.stop() }
        try await waitForTimer(pending: 1)
        XCTAssertEqual(timer.requested, [.seconds(12 * 60)])
        XCTAssertEqual(store.nextChange["primary"], due)
        XCTAssertTrue(started.isEmpty)
    }

    /// A display that shows again after changing out of sight is dated a whole interval from then,
    /// and the timer waits for that date: the pass that writes it counts it too.
    func testADisplayThatShowsAgainIsDatedAWholeIntervalAndTheTimerWaitsForIt() async throws {
        let scheduler = startRotation()
        defer { scheduler.stop() }
        try await waitForTimer(pending: 1)
        playing = false
        outOfSight = true
        clock.addTimeInterval(30 * 60)
        scheduler.evaluate()
        try await waitUntil("the change has its turn") { finished.count >= 1 }
        XCTAssertEqual(applied, ["b"], "it changes behind the windows")
        try await waitForTimer(pending: 1)

        clock.addTimeInterval(10 * 60)
        playing = true
        outOfSight = false
        scheduler.evaluate()
        XCTAssertEqual(store.nextChange["primary"], clock.addingTimeInterval(30 * 60))
        try await waitForTimer(pending: 1)
        XCTAssertEqual(timer.requested.last, .seconds(30 * 60))
        await settle()
        XCTAssertEqual(applied, ["b"], "showing again is not a change")
        XCTAssertEqual(started, ["primary"], "one turn in all: showing again starts none")
    }

    /// The change under way dates the next one. A pass that finds it still waiting for its turn
    /// starts no other, leaves the deadline that passed, and arms no timer for it.
    func testAPassWhileTheDueChangeWaitsForItsTurnStartsNoOther() async throws {
        let scheduler = startRotation()
        defer { scheduler.stop() }
        try await waitForTimer(pending: 1)
        slot = AsyncGate()
        let due = clock.addingTimeInterval(30 * 60)
        clock = due
        scheduler.evaluate()
        try await waitUntil("the change reaches the command slot") { slot.waitingCount > 0 }
        XCTAssertEqual(slot.waitingCount, 1, "the change waits for its turn")

        clock.addTimeInterval(60)
        scheduler.evaluate()
        scheduler.evaluate()
        await settle()
        XCTAssertEqual(started, ["primary"])
        XCTAssertEqual(store.nextChange["primary"], due)
        XCTAssertEqual(timer.pendingCount, 0, "a deadline that passed is not something to sleep until")

        slot.open()
        try await waitUntil("the change has its turn") { finished.count >= 1 }
        XCTAssertEqual(applied, ["b"])
        XCTAssertEqual(started, ["primary"])
        XCTAssertEqual(store.nextChange["primary"], clock.addingTimeInterval(30 * 60))
    }

    /// A due change on a display that cannot play waits for the next evaluation the app delegate
    /// runs when playback or presentation changes, not for a timer.
    func testADueChangeOnADisplayThatCannotPlayWaitsWithoutATimer() async throws {
        let scheduler = startRotation()
        defer { scheduler.stop() }
        try await waitForTimer(pending: 1)
        playing = false
        let due = clock.addingTimeInterval(30 * 60)
        clock = due.addingTimeInterval(60)
        scheduler.evaluate()
        await settle()
        XCTAssertTrue(started.isEmpty)
        XCTAssertEqual(store.nextChange["primary"], due, "the deadline it missed is kept")
        XCTAssertEqual(timer.pendingCount, 0)
    }

    /// How many times one evaluation asks whether a display is out of sight.
    private func questions(inOnePassOf scheduler: PlaylistScheduler) -> Int {
        let before = outOfSightQuestions
        scheduler.evaluate()
        return outOfSightQuestions - before
    }

    /// Whether a display is out of sight is asked only when the answer decides the pass: its change
    /// is due, none is under way, it does not play and it has not already changed out of sight.
    func testAPassAsksWhetherADisplayIsOutOfSightOnlyWhenTheAnswerDecidesIt() async throws {
        let scheduler = startRotation()
        defer { scheduler.stop() }
        playing = false
        XCTAssertEqual(questions(inOnePassOf: scheduler), 0, "its deadline is still ahead")

        clock.addTimeInterval(30 * 60)
        XCTAssertEqual(questions(inOnePassOf: scheduler), 1, "due, and it does not play: the answer is no")
        await settle()
        XCTAssertTrue(started.isEmpty)

        outOfSight = true
        slot = AsyncGate()
        XCTAssertEqual(questions(inOnePassOf: scheduler), 1, "due, and it does not play: the answer is yes")
        try await waitUntil("the change reaches the command slot") { slot.waitingCount > 0 }
        XCTAssertEqual(slot.waitingCount, 1, "it changes behind the windows")
        XCTAssertEqual(questions(inOnePassOf: scheduler), 0, "that change is under way")

        slot.open()
        try await waitUntil("the change has its turn") { finished.count >= 1 }
        XCTAssertEqual(applied, ["b"])
        clock.addTimeInterval(30 * 60)
        XCTAssertEqual(questions(inOnePassOf: scheduler), 0, "due again, but it already changed out of sight")

        playing = true
        outOfSight = false
        XCTAssertEqual(questions(inOnePassOf: scheduler), 0, "it shows again")
        clock.addTimeInterval(30 * 60)
        XCTAssertEqual(questions(inOnePassOf: scheduler), 0, "due, and it plays")
        try await waitUntil("the second change has its turn") { finished.count >= 2 }
        XCTAssertEqual(started, ["primary", "primary"], "one turn for each change")
        XCTAssertEqual(applied, ["b", "c"])
    }

    // MARK: The turn of a change that waited

    private enum Reason: CaseIterable {
        /// The interval ended.
        case timer
        /// The Mac was unlocked.
        case unlock
        /// Someone asked for it.
        case requested
    }

    /// What is true of the display when the waiting change gets its turn.
    private struct TurnState: OptionSet, Hashable {
        let rawValue: Int
        static let playing = TurnState(rawValue: 1)
        static let outOfSight = TurnState(rawValue: 2)
        /// Someone asked for a change while this one waited.
        static let askedMeanwhile = TurnState(rawValue: 4)
    }

    private typealias Turn = (reason: Reason, state: TurnState, made: Bool)

    /// Every reason for a change against everything its turn can find.
    private static let turns: [Turn] = [
        // The timer's change is made while the display plays, or while it is only out of sight.
        (.timer, [.playing], true),
        (.timer, [.playing, .outOfSight], true),
        (.timer, [.outOfSight], true),
        (.timer, [], false),
        // Asked for meanwhile, it runs as asked for.
        (.timer, [.playing, .askedMeanwhile], true),
        (.timer, [.playing, .outOfSight, .askedMeanwhile], true),
        (.timer, [.outOfSight, .askedMeanwhile], true),
        (.timer, [.askedMeanwhile], true),
        // A change for an unlock waits until the display shows: out of sight is not enough.
        (.unlock, [.playing], true),
        (.unlock, [.playing, .outOfSight], true),
        (.unlock, [.outOfSight], false),
        (.unlock, [], false),
        (.unlock, [.playing, .askedMeanwhile], true),
        (.unlock, [.playing, .outOfSight, .askedMeanwhile], true),
        (.unlock, [.outOfSight, .askedMeanwhile], true),
        (.unlock, [.askedMeanwhile], true),
        // A change someone asked for does not wait for anything.
        (.requested, [.playing], true),
        (.requested, [.playing, .outOfSight], true),
        (.requested, [.outOfSight], true),
        (.requested, [], true),
        (.requested, [.playing, .askedMeanwhile], true),
        (.requested, [.playing, .outOfSight, .askedMeanwhile], true),
        (.requested, [.outOfSight, .askedMeanwhile], true),
        (.requested, [.askedMeanwhile], true),
    ]

    /// Starts a change for `reason` on a display that plays, holds it before its turn, puts the
    /// display in `state` and then gives the change its turn.
    private func takeTurn(_ reason: Reason, in state: TurnState) async throws {
        try reset()
        slot = AsyncGate()
        store.update("primary") {
            $0.mode = .rotate
            $0.interval = 30
            $0.trigger = reason == .unlock ? .unlock : .interval
        }
        let scheduler = makeScheduler()
        scheduler.start()
        defer { scheduler.stop() }
        switch reason {
        case .timer:
            clock.addTimeInterval(30 * 60)
            scheduler.evaluate()
        case .unlock:
            scheduler.noteUnlock()
        case .requested:
            XCTAssertTrue(scheduler.skip("primary"))
        }
        try await waitUntil("\(reason): the change reaches the command slot") { slot.waitingCount > 0 }
        XCTAssertEqual(slot.waitingCount, 1, "\(reason): the change waits for its turn")
        playing = state.contains(.playing)
        outOfSight = state.contains(.outOfSight)
        if state.contains(.askedMeanwhile) { XCTAssertTrue(scheduler.skip("primary")) }
        slot.open()
        try await waitUntil("\(reason): the change has its turn") { finished.count >= 1 }
    }

    func testAChangeThatWaitedForItsTurnIsMadeOrDroppedByItsReasonAndWhatItFinds() async throws {
        XCTAssertEqual(Set(Self.turns.map { "\($0.reason) \($0.state.rawValue)" }).count, 24, "every row, once")
        for turn in Self.turns {
            try await takeTurn(turn.reason, in: turn.state)
            let facts = [
                turn.state.contains(.playing) ? "playing" : "not playing",
                turn.state.contains(.outOfSight) ? "out of sight" : "not out of sight",
                turn.state.contains(.askedMeanwhile) ? "asked for meanwhile" : "not asked for meanwhile",
            ]
            let row = "\(turn.reason), \(facts.joined(separator: ", "))"
            XCTAssertEqual(applied, turn.made ? ["b"] : [], row)
            XCTAssertEqual(started, ["primary"], "\(row): one turn, whatever came of it")
        }
    }
}
