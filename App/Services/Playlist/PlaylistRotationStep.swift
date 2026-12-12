import Foundation

/// What one evaluation does for a display whose playlist rotates on a timer.
///
/// `PlaylistScheduler.evaluate()` reads one display's facts, takes the step and acts on it before
/// it reads the next display's: writing a date posts the store's notification, which evaluates
/// every display again inside the same pass, so a step taken from facts read before that write
/// could start a change that is already under way.
enum PlaylistRotationStep: Equatable {
    /// Nothing dates the next change yet, or the display shows again after changing out of sight
    /// and what the user sees now is new to them: the next change is a whole interval from now.
    case date(Date)
    /// The deadline is still ahead, and stands.
    case wait(until: Date)
    /// The change that fell due is under way, and dates the next one.
    case changeUnderWay
    /// The change fell due on a display that plays: it is made now, unless the playlist waits
    /// for the video on screen to finish.
    case dueWhilePlaying(Date)
    /// The change fell due on a display that is only out of sight: it is made behind the windows.
    case dueOutOfSight
    /// The change fell due on a display that cannot play, or that already changed out of sight:
    /// it waits until the display plays or shows again.
    case waitForDisplay

    /// What the scheduler knows of the display.
    struct Facts {
        var now: Date
        /// The playlist's interval, in seconds.
        var interval: TimeInterval
        /// When the next change is due, or nil when nothing dates it yet.
        var due: Date?
        /// Wallpapers play on the display.
        var playing: Bool
        /// A change of the display waits for its turn or is being made.
        var changeUnderWay: Bool
        /// The display changed while out of sight, under the playlist it still has, and has not
        /// shown since.
        var changedOutOfSight: Bool
    }

    /// The step for `facts`. `isOutOfSight` answers whether the display is paused only because
    /// nobody can see it. It is asked only when the answer decides the step: the change is due,
    /// none is under way, the display does not play and it has not changed out of sight already.
    static func classify(_ facts: Facts, isOutOfSight: () -> Bool) -> PlaylistRotationStep {
        guard let due = facts.due else { return .date(facts.now.addingTimeInterval(facts.interval)) }
        if facts.playing, facts.changedOutOfSight { return .date(facts.now.addingTimeInterval(facts.interval)) }
        if due > facts.now { return .wait(until: due) }
        if facts.changeUnderWay { return .changeUnderWay }
        if facts.playing { return .dueWhilePlaying(due) }
        if !facts.changedOutOfSight, isOutOfSight() { return .dueOutOfSight }
        return .waitForDisplay
    }
}
