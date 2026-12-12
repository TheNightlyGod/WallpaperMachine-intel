/// Why a rotating display changes to its next wallpaper. The change waits for its turn in the
/// display's command slot, and when the turn comes its reason says whether what the display is
/// doing still lets it run.
enum PlaylistChangeReason {
    /// The interval ended.
    case timer
    /// The Mac was unlocked. The number tells that unlock from the one before.
    case unlock(UInt64)
    /// Someone asked for it.
    case requested

    /// Whether what the display is doing lets the change run when its turn comes. One that was
    /// asked for does not wait for anything, and neither does one that someone asked to move
    /// along while it waited (`askedMeanwhile`). The timer's change is made while the display
    /// plays, or while it is only out of sight; a change for an unlock waits until the display
    /// shows, so out of sight is not enough for it and is not asked. Nothing more is asked once
    /// the answer is known.
    func mayRun(askedMeanwhile: Bool, isPlaying: () -> Bool, isOutOfSight: () -> Bool) -> Bool {
        switch self {
        case .requested: true
        case .timer: askedMeanwhile || isPlaying() || isOutOfSight()
        case .unlock: askedMeanwhile || isPlaying()
        }
    }
}
