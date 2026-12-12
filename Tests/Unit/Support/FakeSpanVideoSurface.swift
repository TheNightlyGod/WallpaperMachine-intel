import AppKit

@testable import WallpaperMachine

/// Fake native video surface for testing `NativeVideoWallpaperHost` span coordination without desktop windows.
@MainActor
final class FakeSpanVideoSurface: NativeVideoSurface {
    let displayID: UInt32
    let isFollower: Bool
    let leaderDisplayID: UInt32?
    let windowNumber: Int
    var posterLayer: CALayer? = CALayer()
    var isReadyForDisplay = true
    var onReadyForDisplay: (@MainActor () -> Void)? {
        didSet { if isReadyForDisplay { onReadyForDisplay?() } }
    }
    var onPreparationFailure: (@MainActor (UInt64, String, Bool) -> Void)?
    var onAudioDropped: (@MainActor (String) -> Void)?
    var onHealthEvent: (@MainActor (NativeVideoHealthEvent) -> Void)?

    private(set) var frame: NSRect
    private(set) var spanDisplays: [DisplayConfiguration.Display]?
    private(set) var clearedSpanCount = 0
    private(set) var trimRange: VideoTrimRange?
    private(set) var userPaused = false
    private(set) var presentationSuspended = false
    private(set) var volume: Float = 1
    private(set) var muted = false
    private(set) var presented = false
    private(set) var stopped = false
    private var loopWatchHandler: (@MainActor () -> Void)?

    init(
        displayID: UInt32, frame: NSRect, windowNumber: Int,
        isFollower: Bool = false, leaderDisplayID: UInt32? = nil,
        initiallyReady: Bool = true
    ) {
        self.displayID = displayID
        self.frame = frame
        self.windowNumber = windowNumber
        self.isFollower = isFollower
        self.leaderDisplayID = leaderDisplayID
        self.isReadyForDisplay = initiallyReady
    }

    func markReady() {
        guard !stopped else { return }
        isReadyForDisplay = true
        onReadyForDisplay?()
    }

    func fireLoopEnd() {
        guard !stopped, let handler = loopWatchHandler else { return }
        loopWatchHandler = nil
        handler()
    }

    func setScreenFrame(_ frame: NSRect) { self.frame = frame }
    func setVolume(_ volume: Float, muted: Bool) { self.volume = volume; self.muted = muted }
    func setScaling(_ mode: BridgeScalingMode, factor: Double, pan: NativeVideoLayout.Pan) {}
    func setEngineOptions(_ options: WallpaperEngineOptions, lut: VideoLut?, borderColor: CGColor?) {}
    func setTrimRange(_ range: VideoTrimRange?) { trimRange = range }
    func setSpanDisplays(_ displays: [DisplayConfiguration.Display], displayID: UInt32) {
        spanDisplays = displays
    }
    func clearSpanLayout() {
        spanDisplays = nil
        clearedSpanCount += 1
    }
    func setUserPaused(_ paused: Bool) { userPaused = paused }
    func setPresentationSuspended(_ suspended: Bool) { presentationSuspended = suspended }
    var isPlaying: Bool { !stopped && !userPaused && !presentationSuspended }
    func posterImage() async -> CGImage? { nil }
    var stateSummary: String { "fake" }
    func restartPlayback(reason: String) -> Bool { false }
    func verifyPlayback(reason: String) {}
    func watchNextLoop(_ handler: @escaping @MainActor () -> Void) -> Bool {
        guard !stopped else { return false }
        loopWatchHandler = handler
        return true
    }
    func cancelLoopWatch() { loopWatchHandler = nil }
    func present() { presented = true }
    func stop() { stopped = true; loopWatchHandler = nil }
}
