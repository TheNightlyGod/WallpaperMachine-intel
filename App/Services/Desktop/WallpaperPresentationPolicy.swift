import AppKit

/// Visibility of the wallpaper surface on one display.
struct WallpaperSurfaceVisibility: Equatable, Sendable {
    let displayID: UInt32
    let isVisible: Bool
}

/// The AppKit window attributes used to decide wallpaper visibility.
@MainActor
protocol WallpaperPresentationWindow {
    var wallpaperDisplayID: UInt32? { get }
    var occlusionState: NSWindow.OcclusionState { get }
    var isVisible: Bool { get }
    var isOnActiveSpace: Bool { get }
}

extension NSWindow: WallpaperPresentationWindow {
    var wallpaperDisplayID: UInt32? { screen.flatMap(SystemDisplays.id(of:)) }
}

/// Strongest global presentation wins: `.unloaded` > `.suspended` > `.running`.
enum GlobalPresentation: Comparable, Sendable {
    case running
    case suspended
    case unloaded

    private var rank: Int {
        switch self {
        case .running: 0
        case .suspended: 1
        case .unloaded: 2
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }

    var logLabel: String {
        switch self {
        case .running: "resumed"
        case .suspended: "suspended"
        case .unloaded: "unloaded"
        }
    }
}

/// Suspends wallpaper presentation per display while no pixel from that display
/// can reach the user, or, when the user chose to pause for it, while
/// other windows cover that display's working area, or, if the user chose to
/// play only where they are working, while the pointer is on another display
/// that still shows its wallpaper; and globally only for conditions that really
/// do cover every screen.
/// Suspension never changes the user's Play/Pause choice: the bridge composes
/// this signal with the playback state and restores playback when it clears.
///
/// The split matters for power: a window covering the wallpaper on one display
/// must stop that display's decoding and rendering, and must not stop a display
/// the user is still looking at. Display sleep, session lock, a session switched away
/// from (fast user switching), app rules and other-app audio can also suspend or unload
/// every display, and mute wallpaper
/// audio, without touching that choice. The user's own mute of every wallpaper silences them
/// as well, whatever the rules say, and leaves each wallpaper's saved sound alone.
///
/// Other-app audio can instead turn wallpapers down: a gain (`audioGain`) every wallpaper's own
/// volume is multiplied by while that sound lasts. It is a channel of its own beside the mute, so
/// a mute from anywhere still silences, and no saved volume is rewritten.
///
/// A covered desktop can act on sound instead of pausing (`DesktopCoveredAction.mute` and
/// `.reduceVolume`). The mute and the gain reach every display at once, so that choice holds only
/// while other windows cover the working area of every display whose wallpaper is in view
/// (`isDesktopCoveredForSound`): a wallpaper still in view anywhere keeps its sound. It waits for
/// the same settle as a covered display's pause, and uncovering any of them lifts it at once.
///
/// A further channel, beside presentation and audio, carries the conditions that chose Reduced
/// quality (`QualityReduction`): wallpapers keep presenting, only at a lower frame-rate ceiling
/// and render scale. It is decided and acknowledged on its own, never changes
/// `globalPresentation` or `suspendedDisplayIDs`, and is released on `stop()`.
@MainActor
final class WallpaperPresentationPolicy {
    typealias ApplyCompletion = @MainActor (Result<Void, Error>) -> Void

    private let workspaceCenter: NotificationCenter
    private let lockCenter: NotificationCenter
    private let windowCenter: NotificationCenter
    private let surfaces: @MainActor () -> [WallpaperSurfaceVisibility]
    private let sessionState: @MainActor () -> WallpaperPresentationAuthority.SessionState
    /// Optional live hardware probe (`DisplayPowerProbe.system.displaysAsleep(for: nil)`) used on
    /// startup, wake, screen-parameter changes and session transitions so missed sleep or wake
    /// notifications cannot leave displays misclassified. Nil in unit tests that drive notifications
    /// directly without display hardware.
    private let displaysAsleepProbe: (@MainActor () -> Bool)?
    private let displaySleepAction: @MainActor () -> DisplaySleepAction
    private let hidesWindowsForScreenTime: @MainActor () -> Bool
    private let appRuleActions: @MainActor () -> Set<AppRuleAction>
    private let otherAudioActive: @MainActor () -> Bool
    private let otherAudioAction: @MainActor () -> OtherAudioAction
    /// The share of its own volume a wallpaper keeps under Reduce volume, from 0 to 1: one level
    /// for other-app sound and for a covered desktop.
    private let otherAudioVolume: @MainActor () -> Float
    private let userMuted: @MainActor () -> Bool
    private let desktopCoveredAction: @MainActor () -> DesktopCoveredAction
    private let keepsCoverageProbes: @MainActor () -> Bool
    private let coveredDisplays: @MainActor () -> Set<UInt32>
    /// The last Space snapshot, not a window-server query during an occlusion callback.
    private let nonDesktopDisplays: @MainActor () -> Set<UInt32>
    private let inactiveDisplays: @MainActor (Set<UInt32>) -> Set<UInt32>
    private let screenLayout: @MainActor () -> [NSRect]
    private let requestedQualityReductions: @MainActor () -> Set<QualityReduction>
    /// Owned only when using the system inputs.
    private let probes: WallpaperCoverageProbes?
    private let occlusionSettleDelay: Duration
    private let counters: RuntimeCounters
    private let applyGlobal: @MainActor (GlobalPresentation, @escaping ApplyCompletion) -> Void
    private let applyDesktopWindowsHidden: @MainActor (Bool) -> Void
    private let applyAudio: @MainActor (Bool, @escaping ApplyCompletion) -> Void
    private let applyAudioGain: @MainActor (Float, @escaping ApplyCompletion) -> Void
    private let applyQuality: @MainActor (Set<QualityReduction>, @escaping ApplyCompletion) -> Void
    private let applyDisplay: @MainActor (UInt32, Bool, @escaping ApplyCompletion) -> Void

    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var displaysAsleep = false
    /// The session's lock state as the window server last reported it. Asking is a
    /// synchronous round trip, and evaluate() runs after every snapshot the engine
    /// applies, so it is asked again only where the answer can have changed: a lock
    /// or unlock, waking displays, a user switch, and every evaluation while the
    /// session counts as locked or switched away, so a stale answer can never hold the
    /// wallpaper.
    private var sessionLocked = false
    /// False while fast user switching has another session (or the login window) on the
    /// screens, read from the same answer as the lock. A session whose answer leaves the
    /// key out counts as on the console.
    private var sessionOnConsole = true
    /// Set until the first evaluation, which covers a session locked before start().
    private var sessionLockStale = true
    /// The screens and working areas the last screen change found.
    private var evaluatedScreenLayout: [NSRect]?
    private var settle: Task<Void, Never>?
    private var spaceRecheck: Task<Void, Never>?
    private var appliedGlobal: GlobalPresentation? = .running
    private var appliedAudio: Bool? = false
    /// The gain the bridge was last told; it starts at each wallpaper's own volume. Nil after a
    /// failed delivery. Compared as a number, so a new level is sent while the rule already holds.
    private var appliedAudioGain: Float? = 1
    /// What the bridge was last told to reduce for; it starts unthrottled. Nil after a failed delivery.
    private var appliedQuality: Set<QualityReduction>? = []
    /// Acknowledged state per display. A display with no entry has never been
    /// told anything, so it is presenting.
    private var appliedDisplays: [UInt32: Bool] = [:]
    /// Displays whose decision still has to reach the renderer, including one
    /// whose delivery failed; a later evaluation retries it.
    private var pendingDisplays: Set<UInt32> = []
    /// Displays whose last delivery failed, so the renderer's state for them is unknown. Kept
    /// across a disconnect, as an acknowledged suspension is.
    private var failedDisplays: Set<UInt32> = []
    private var deliveryInFlight = false
    /// Conditions under which no display at all can present, and how hard.
    private(set) var globalPresentation: GlobalPresentation = .running
    /// Whether desktop-level windows are currently withdrawn (`orderOut`) from WindowServer:
    /// always while displays sleep, the screen is locked or another user session has the console,
    /// and additionally while any global pause/stop rule holds when `hidesWindowsForScreenTime` is on.
    private(set) var desktopWindowsHidden = false
    /// Wallpaper audio held down by the user's mute of every wallpaper, a mute rule, a covered
    /// desktop or other-app audio.
    private(set) var isAudioSuppressed = false
    /// What every wallpaper's own volume is multiplied by: 1 unless another app plays sound or
    /// windows cover the desktop, and the user chose to turn wallpapers down for it.
    private(set) var audioGain: Float = 1
    /// Other windows have covered the working area of every display whose wallpaper is in view for
    /// the settle delay, while the covered-desktop choice acts on sound. Kept while no wallpaper is
    /// in view at all (a full-screen app, sleeping displays, or covered displays that the choice,
    /// changed to Pause, now pauses), so none of those brings a burst of sound; cleared at once
    /// when a wallpaper is in view uncovered or the choice becomes Keep running.
    private(set) var isDesktopCoveredForSound = false
    /// The conditions asking for the reduced-quality profile, whatever presentation does.
    private(set) var qualityReductions: Set<QualityReduction> = []
    /// Displays suspended on their own, by occlusion or a covered working area.
    private(set) var suspendedDisplayIDs: Set<UInt32> = []

    /// True when presentation is suspended or unloaded. Occlusion of one display
    /// does not set this.
    var isSuspended: Bool { globalPresentation != .running }

    /// Nobody is at the Mac: the displays sleep or the session is locked. An app rule or the
    /// Focus filter suspends presentation too, but while someone works. A session switched away
    /// from the console pauses its wallpapers but does not count: someone may still be watching
    /// it remotely, and an automatic update must not restart it then.
    var isUnattended: Bool { displaysAsleep || sessionLocked }

    /// The suspended displays that something hides from the user (a full-screen app, a covered
    /// working area), leaving out the ones paused only because they chose to play where they work
    /// and are elsewhere. The unattended update alert waits for the first and not for the second.
    /// A display the user is not using that a full-screen app also fills is hidden: being idle
    /// by choice does not make that app's window any less in the way of a modal alert.
    var hiddenDisplayIDs: Set<UInt32> {
        suspendedDisplayIDs.subtracting(idleInPlainSight(surfaces()))
    }

    /// Whether the display is suspended only because the user is working on another one: its
    /// wallpaper is on screen, nothing covers it and no full-screen app is on it. A web page on
    /// such a display still owes it a first frame before it stops; on a hidden display it owes none.
    func isSuspendedInPlainSight(displayID: UInt32) -> Bool {
        idleInPlainSight(surfaces()).contains(displayID)
    }

    /// Called once the bridge has accepted a resume: the whole desktop running
    /// again after a suspend or unload, or one display running again after its
    /// own suspension. Not called for a suspension, for a first delivery to a
    /// display that was never told anything, for a resume the bridge refused
    /// (a refused one is delivered again and is announced when it lands), or for
    /// the resume `stop()` delivers on teardown.
    var onResumed: (@MainActor () -> Void)?

    /// Called once each time the session goes from locked to unlocked, after the decision that
    /// follows from it (`globalPresentation`) has been made. It comes from the corrected lock
    /// state and not from the unlock notification, so an unlock whose notification was lost is
    /// still reported by the next evaluation. Not called for a session that was already locked
    /// when `start()` ran (nothing was seen to unlock), nor for `stop()`. Callers must only read
    /// the policy from it: it runs inside `evaluate()`.
    var onSessionUnlocked: (@MainActor () -> Void)?
    /// Called after an evaluation that finds `isUnattended` changed since the last one reported.
    /// Like `onSessionUnlocked`, it runs inside `evaluate()`, so callers must only read the policy.
    var onAttendanceChanged: (@MainActor () -> Void)?
    private var reportedUnattended = false

    /// Between `start()` and `stop()`.
    private var isRunning: Bool { !observers.isEmpty }

    /// Closures are optional so their `@MainActor` defaults are built inside
    /// this (already `@MainActor`) initializer rather than in a default-argument
    /// expression evaluated in the caller's isolation.
    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        lockCenter: NotificationCenter = DistributedNotificationCenter.default(),
        windowCenter: NotificationCenter = .default,
        surfaces: (@MainActor () -> [WallpaperSurfaceVisibility])? = nil,
        windows: (@MainActor () -> [any WallpaperPresentationWindow])? = nil,
        probeOcclusion: (@MainActor (UInt32) -> NSWindow.OcclusionState?)? = nil,
        spaceTopology: WallpaperSpaceMonitor.Provider? = nil,
        sessionState: (@MainActor () -> WallpaperPresentationAuthority.SessionState)? = nil,
        displaysAsleepProbe: (@MainActor () -> Bool)? = nil,
        displaySleepAction: (@MainActor () -> DisplaySleepAction)? = nil,
        hidesWindowsForScreenTime: (@MainActor () -> Bool)? = nil,
        appRuleActions: (@MainActor () -> Set<AppRuleAction>)? = nil,
        otherAudioActive: (@MainActor () -> Bool)? = nil,
        otherAudioAction: (@MainActor () -> OtherAudioAction)? = nil,
        otherAudioVolume: (@MainActor () -> Float)? = nil,
        userMuted: (@MainActor () -> Bool)? = nil,
        desktopCoveredAction: (@MainActor () -> DesktopCoveredAction)? = nil,
        keepsCoverageProbes: (@MainActor () -> Bool)? = nil,
        coveredDisplays: (@MainActor () -> Set<UInt32>)? = nil,
        nonDesktopDisplays: (@MainActor () -> Set<UInt32>)? = nil,
        inactiveDisplays: (@MainActor (Set<UInt32>) -> Set<UInt32>)? = nil,
        screenLayout: (@MainActor () -> [NSRect])? = nil,
        qualityReductions: (@MainActor () -> Set<QualityReduction>)? = nil,
        occlusionSettleDelay: Duration = .seconds(1),
        counters: RuntimeCounters? = nil,
        applyGlobal: @escaping @MainActor (GlobalPresentation, @escaping ApplyCompletion) -> Void,
        applyDesktopWindowsHidden: (@MainActor (Bool) -> Void)? = nil,
        applyAudio: (@MainActor (Bool, @escaping ApplyCompletion) -> Void)? = nil,
        applyAudioGain: (@MainActor (Float, @escaping ApplyCompletion) -> Void)? = nil,
        applyQuality: (@MainActor (Set<QualityReduction>, @escaping ApplyCompletion) -> Void)? = nil,
        applyDisplay: @escaping @MainActor (UInt32, Bool, @escaping ApplyCompletion) -> Void
    ) {
        self.workspaceCenter = workspaceCenter
        self.lockCenter = lockCenter
        self.windowCenter = windowCenter
        self.sessionState = sessionState ?? { .current() }
        self.displaysAsleepProbe = displaysAsleepProbe
        self.displaySleepAction = displaySleepAction ?? { .pause }
        self.hidesWindowsForScreenTime = hidesWindowsForScreenTime ?? { false }
        self.appRuleActions = appRuleActions ?? { [] }
        self.otherAudioActive = otherAudioActive ?? { false }
        self.otherAudioAction = otherAudioAction ?? { .keepRunning }
        self.otherAudioVolume = otherAudioVolume ?? { 1 }
        self.userMuted = userMuted ?? { false }
        self.desktopCoveredAction = desktopCoveredAction ?? { .keepRunning }
        self.keepsCoverageProbes = keepsCoverageProbes ?? { false }
        let probes = surfaces == nil && windows == nil && coveredDisplays == nil && probeOcclusion == nil
            ? WallpaperCoverageProbes() : nil
        self.probes = probes
        self.coveredDisplays = coveredDisplays ?? { probes?.coveredDisplayIDs() ?? [] }
        if let surfaces {
            self.surfaces = surfaces
        } else {
            let probeOcclusion = probeOcclusion ?? { probes?.occlusionState(on: $0) }
            let spaceTopology = spaceTopology ?? { WallpaperSpaceMonitor.shared.displays }
            self.surfaces = {
                if let windows {
                    return Self.windowSurfaces(windows(), probeOcclusion: probeOcclusion, spaceTopology: spaceTopology)
                }
                let systemWindows = Self.wallpaperWindows().lazy.map { $0 as any WallpaperPresentationWindow }
                return Self.windowSurfaces(systemWindows, probeOcclusion: probeOcclusion, spaceTopology: spaceTopology)
            }
        }
        self.nonDesktopDisplays = nonDesktopDisplays ?? { [] }
        self.inactiveDisplays = inactiveDisplays ?? { _ in [] }
        self.screenLayout = screenLayout ?? { Self.systemScreenLayout() }
        requestedQualityReductions = qualityReductions ?? { [] }
        self.occlusionSettleDelay = occlusionSettleDelay
        self.counters = counters ?? .shared
        self.applyGlobal = applyGlobal
        self.applyDesktopWindowsHidden = applyDesktopWindowsHidden ?? { _ in }
        self.applyAudio = applyAudio ?? { _, completion in completion(.success(())) }
        self.applyAudioGain = applyAudioGain ?? { _, completion in completion(.success(())) }
        self.applyQuality = applyQuality ?? { _, completion in completion(.success(())) }
        self.applyDisplay = applyDisplay
    }

    func start() {
        guard observers.isEmpty else { return }
        for (name, asleep) in [
            (NSWorkspace.screensDidSleepNotification, true),
            (NSWorkspace.screensDidWakeNotification, false),
            (NSWorkspace.willSleepNotification, true),
        ] {
            observers.append((workspaceCenter, workspaceCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.displaysAsleep = asleep
                    // A lock taken while the displays slept may have posted nothing.
                    if !asleep { self.sessionLockStale = true }
                    self.evaluate()
                }
            }))
        }
        observers.append((workspaceCenter, workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.displaysAsleep = self.displaysAsleepProbe?() ?? false
                self.sessionLockStale = true
                self.evaluate()
            }
        }))
        // Switching users away and back changes the session without a lock notification:
        // away, another session has the screens; back, this one has them again.
        for name in [
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            observers.append((workspaceCenter, workspaceCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sessionLockChanged() }
            }))
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            observers.append((lockCenter, lockCenter.addObserver(
                forName: .init(name), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sessionLockChanged() }
            }))
        }
        // object: nil — the control panel appearing over the desktop is exactly
        // what changes a wallpaper window's occlusion, and evaluate() recomputes
        // from every wallpaper window anyway.
        observers.append((windowCenter, windowCenter.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }))
        // AppKit can expose a desktop preview before leaving a full-screen Space. Wait for
        // the monitor's updated topology, then evaluate even if visibility never changes again.
        observers.append((windowCenter, windowCenter.addObserver(
            forName: WallpaperSpaceMonitor.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.spaceChanged() }
        }))
        // A resolution change or the Dock appearing moves the working area the
        // coverage probes measure.
        observers.append((windowCenter, windowCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersChanged() }
        }))
        evaluatedScreenLayout = screenLayout()
        if let probe = displaysAsleepProbe {
            displaysAsleep = probe()
        }
        evaluate()
    }

    private func spaceChanged() {
        spaceRecheck?.cancel()
        spaceRecheck = nil
        evaluate()
        // The topology can arrive before AppKit updates isOnActiveSpace. Neither the wallpaper
        // nor a probe is guaranteed to emit an occlusion event when that bit catches up.
        // A window may temporarily have no screen, even though its renderer remains suspended.
        let waiting = suspendedDisplayIDs.union(appliedDisplays.compactMap { $0.value ? $0.key : nil })
            .union(failedDisplays).subtracting(nonDesktopDisplays())
        guard isRunning, !waiting.isEmpty else { return }
        spaceRecheck = Task { [weak self] in
            defer { if !Task.isCancelled { self?.spaceRecheck = nil } }
            for delay: Duration in [.milliseconds(100), .milliseconds(300)] {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let stillWaiting = waiting.filter {
                    self.suspendedDisplayIDs.contains($0) || self.appliedDisplays[$0] == true
                        || self.failedDisplays.contains($0)
                }
                guard !stillWaiting.isEmpty else { return }
                // Leave the ordinary suspension settle alone unless a display can resume.
                if self.currentSurfaces().contains(where: { $0.isVisible && stillWaiting.contains($0.displayID) }) {
                    self.evaluate()
                }
            }
        }
    }

    /// An XDR display posts a screen change for every frame of an EDR headroom ramp.
    /// Only a screen or working area that moved — or a display-sleep state change detected
    /// via `displaysAsleepProbe` — changes what the policy decides from here.
    private func screenParametersChanged() {
        let layout = screenLayout()
        let probedSleep = displaysAsleepProbe?()
        let sleepChanged = probedSleep.map { $0 != displaysAsleep } ?? false
        guard layout != evaluatedScreenLayout || sleepChanged else { return }
        if let probedSleep { displaysAsleep = probedSleep }
        evaluatedScreenLayout = layout
        evaluate()
    }

    private func sessionLockChanged() {
        sessionLockStale = true
        evaluate()
    }

    func stop() {
        spaceRecheck?.cancel()
        spaceRecheck = nil
        settle?.cancel()
        settle = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        probes?.removeAll()
        if desktopWindowsHidden {
            desktopWindowsHidden = false
            applyDesktopWindowsHidden(false)
        }
        displaysAsleep = false
        sessionLocked = false
        sessionOnConsole = true
        sessionLockStale = true
        evaluatedScreenLayout = nil
        // Teardown must never leave a surface suspended, muted or turned down.
        pendingDisplays.formUnion(suspendedDisplayIDs)
        suspendedDisplayIDs.removeAll()
        globalPresentation = .running
        isAudioSuppressed = false
        audioGain = 1
        isDesktopCoveredForSound = false
        qualityReductions = []
        deliverPending()
    }

    /// Every window kind that hosts wallpaper pixels: the renderer's Metal
    /// window, the web wallpaper window, and the two native video windows (AVFoundation's and the
    /// WebM player's). A backend
    /// missing from this list is invisible to occlusion tracking, so its
    /// display would never be suspended or resumed.
    static let wallpaperWindowClassNames = [
        "MWEWallpaperDesktopWindow",
        "MWEWebWallpaperDesktopWindow",
        "MWENativeVideoDesktopWindow",
        "MWENativeVideoSpanDesktopWindow",
        "MWEWebMVideoDesktopWindow",
        "MWEStillImageSpanDesktopWindow",
    ]

    static func isWallpaperWindow(_ window: NSWindow) -> Bool {
        wallpaperWindowClassNames.contains { name in
            NSClassFromString(name).map { window.isKind(of: $0) } ?? false
        }
    }

    static func wallpaperWindows() -> [NSWindow] {
        NSApp.windows.filter(isWallpaperWindow)
    }

    /// The wallpaper windows from the front one back, so a display that briefly has two (one
    /// replacing the other) lists the one on top first.
    static func orderedWallpaperWindows() -> [NSWindow] {
        NSApp.orderedWindows.filter(isWallpaperWindow)
    }

    /// Wallpaper visibility grouped by display. A display counts as visible
    /// when any of its wallpaper windows is visible, so a second window that
    /// AppKit reports as occluded cannot hide a live one.
    private static func windowSurfaces(
        _ windows: some Sequence<any WallpaperPresentationWindow>,
        probeOcclusion: (UInt32) -> NSWindow.OcclusionState?,
        spaceTopology: WallpaperSpaceMonitor.Provider
    ) -> [WallpaperSurfaceVisibility] {
        var visibility: [UInt32: Bool] = [:]
        for window in windows {
            guard let displayID = window.wallpaperDisplayID,
                  visibility[displayID] != true else { continue }
            // AppKit's positive signal also permits an early resume during a preview. For a
            // negative signal, require an exposed probe and an ordered window on the active
            // desktop. Space membership alone cannot tell whether other windows hide it.
            visibility[displayID] = window.occlusionState.contains(.visible)
                || (probeOcclusion(displayID)?.contains(.visible) == true
                    && spaceTopology()?[String(displayID)]?.current != nil
                    && window.isVisible && window.isOnActiveSpace)
        }
        return visibility
            .map { WallpaperSurfaceVisibility(displayID: $0.key, isVisible: $0.value) }
            .sorted { $0.displayID < $1.displayID }
    }

    /// Each screen's frame and working area: what the coverage probes cover.
    static func systemScreenLayout() -> [NSRect] {
        NSScreen.screens.flatMap { [$0.frame, $0.visibleFrame] }
    }

    /// Wallpaper visibility with a covered working area counted as hidden when
    /// the user chose to pause for it, and the displays the user is not using
    /// when they chose to play only on the one they are.
    private func currentSurfaces() -> [WallpaperSurfaceVisibility] {
        let current = surfaces()
        let hidden = hiddenFromView(current)
        let hiddenByPolicy = hidden.union(unusedDisplays(in: current, hidden: hidden))
        guard !hiddenByPolicy.isEmpty else { return current }
        return current.map { surface in
            hiddenByPolicy.contains(surface.displayID)
                ? WallpaperSurfaceVisibility(displayID: surface.displayID, isVisible: false)
                : surface
        }
    }

    /// The displays whose wallpaper the user cannot see, whichever display they are using: no
    /// pixel of it on screen (a full-screen app, another Space) or, when a covered working area
    /// pauses, other windows over that area.
    private func hiddenFromView(_ current: [WallpaperSurfaceVisibility]) -> Set<UInt32> {
        var hidden = Set(current.filter { !$0.isVisible }.map(\.displayID))
        // A Mission Control preview is not an active desktop, even when AppKit calls its
        // wallpaper visible. Keep its last frame until that display leaves the full-screen Space.
        hidden.formUnion(nonDesktopDisplays())
        if desktopCoveredAction() == .pause { hidden.formUnion(coveredDisplays()) }
        return hidden
    }

    /// The displays in `current` the user is not using, when they chose to play only where they
    /// are. Only while a display in use shows its wallpaper: hiding that display pauses it alone
    /// and leaves the others playing, and an answer that names every display, a mistake, cannot
    /// freeze the desktop.
    private func unusedDisplays(in current: [WallpaperSurfaceVisibility], hidden: Set<UInt32>) -> Set<UInt32> {
        let known = Set(current.map(\.displayID))
        let inactive = inactiveDisplays(known).intersection(known)
        return known.subtracting(inactive).isSubset(of: hidden) ? [] : inactive
    }

    /// The displays the user is not using whose wallpaper nothing else hides: on screen, not
    /// under a full-screen app and, when a covered working area pauses, not under other windows.
    /// Only for these is not being used the one reason to stop. A display that is idle and also
    /// hidden is not here, because its wallpaper would be stopped for the hiding alone.
    private func idleInPlainSight(_ current: [WallpaperSurfaceVisibility]) -> Set<UInt32> {
        let hidden = hiddenFromView(current)
        return unusedDisplays(in: current, hidden: hidden).subtracting(hidden)
    }

    /// What windows do to the wallpapers in view, for a covered-desktop choice that acts on sound:
    /// true while they cover the working area of every display whose wallpaper is in view (on
    /// screen and not paused for a full-screen app or for the user working elsewhere), false while
    /// one of those is uncovered or the choice is Keep running, and nil while no wallpaper is in
    /// view at all, which leaves the last answer standing. Under Pause a covered display is out of
    /// view already, so it is never true, and a desktop covered while the choice changed to Pause
    /// stays quiet until a wallpaper shows uncovered.
    private func soundCoverage(_ current: [WallpaperSurfaceVisibility]) -> Bool? {
        let action = desktopCoveredAction()
        guard action.watchesCoverage else { return false }
        let inView = Set(current.filter(\.isVisible).map(\.displayID))
        guard !inView.isEmpty else { return nil }
        return action.actsOnSound && inView.isSubset(of: coveredDisplays())
    }

    /// Windows have covered every wallpaper in view for the settle delay: the covered-desktop
    /// choice now mutes or turns down every wallpaper.
    private func coverSound() {
        guard !isDesktopCoveredForSound else { return }
        isDesktopCoveredForSound = true
        AppLog.info("windows cover every wallpaper in view")
        adoptAudio()
    }

    /// Probes exist only while a covered desktop pauses or acts on sound, or while
    /// `keepsCoverageProbes` asks for their occlusion changes (the sign `AppRuleMonitor` takes
    /// that the app in front lost or regained its windows), and never while desktop windows are
    /// withdrawn or unloaded, so keeping the wallpaper running or withdrawn costs no extra windows.
    /// Kept for that alone, a covered probe pauses nothing.
    private func syncProbes(hiding: Bool) {
        guard let probes, !observers.isEmpty else { return }
        if !hiding && (desktopCoveredAction().watchesCoverage || keepsCoverageProbes()) {
            probes.sync()
        } else {
            probes.removeAll()
        }
    }

    /// Retry unacknowledged delivery even when visibility is unchanged.
    func evaluate() {
        // Reported when evaluate() returns, whichever path it takes, so `globalPresentation` is
        // already settled for the callback.
        var unlocked = false
        defer {
            if unlocked { onSessionUnlocked?() }
            if isUnattended != reportedUnattended {
                reportedUnattended = isUnattended
                onAttendanceChanged?()
            }
        }
        if sessionLockStale || sessionLocked || !sessionOnConsole {
            let wasLocked = sessionLocked
            let wasOnConsole = sessionOnConsole
            let session = sessionState()
            sessionLocked = session.locked
            sessionOnConsole = session.onConsole
            sessionLockStale = false
            unlocked = wasLocked && !sessionLocked
            if unlocked { AppLog.info("session unlocked") }
            if wasOnConsole != sessionOnConsole {
                AppLog.info(sessionOnConsole ? "session is on the console again" : "session switched away from the console")
            }
            if let probe = displaysAsleepProbe {
                if !displaysAsleep, sessionLocked || !sessionOnConsole, probe() {
                    displaysAsleep = true
                } else if displaysAsleep, unlocked || (!wasOnConsole && sessionOnConsole), !probe() {
                    displaysAsleep = false
                }
            }
        }
        let presentation = resolvedPresentation()
        let hideWindows = resolvedDesktopWindowsHidden(presentation: presentation)
        let quality = requestedQualityReductions()
        if desktopWindowsHidden != hideWindows {
            desktopWindowsHidden = hideWindows
            AppLog.info(hideWindows ? "desktop windows hidden" : "desktop windows restored")
            applyDesktopWindowsHidden(hideWindows)
        }
        syncProbes(hiding: hideWindows || presentation == .unloaded)
        if hideWindows {
            // While desktop windows are intentionally ordered out by this policy, AppKit reports
            // them invisible/occluded; do not let that pollute per-display occlusion state.
            settle?.cancel()
            settle = nil
            if presentation != globalPresentation {
                globalPresentation = presentation
                AppLog.info("presentation \(presentation.logLabel)")
            }
            adoptAudio()
            adopt(quality: quality)
            deliverPending()
            return
        }
        let current = currentSurfaces()
        let hidden = Set(current.filter { !$0.isVisible }.map(\.displayID))
        let known = Set(current.map(\.displayID))
        // A covered desktop that acts on sound lets go at once and takes hold after the settle,
        // as a covered display's pause does.
        let coverage = soundCoverage(current)
        if coverage == false, isDesktopCoveredForSound {
            isDesktopCoveredForSound = false
            AppLog.info("a wallpaper in view is uncovered")
        }
        // A covered wallpaper resuming from any per-display pause must take the sound setting
        // first (including Pause -> Mute/Reduce volume). Another settle would let it play at full
        // volume meanwhile, even if a sibling display only just became covered. With no paused
        // wallpaper resuming, sound keeps the ordinary coverage settle below. A disconnect clears
        // the desired pause but retains the acknowledged or unknown bridge state, so include the
        // same retained pauses that reconciliation below can resume.
        if coverage == true, !isDesktopCoveredForSound,
           known.subtracting(hidden).contains(where: {
               suspendedDisplayIDs.contains($0) || appliedDisplays[$0] == true || failedDisplays.contains($0)
           }) {
            coverSound()
        }
        let coversSound = coverage == true && !isDesktopCoveredForSound
        settle?.cancel()
        settle = nil

        // A display that is gone gets no decisions, but what was acknowledged
        // for it stays: the bridge and the web and video hosts keep a suspended
        // display suspended across a disconnect. When it returns visible it is
        // resumed; when it returns hidden it is still suspended and stays so.
        pendingDisplays.formIntersection(known)
        suspendedDisplayIDs.formIntersection(known)
        for displayID in known where (appliedDisplays[displayID] == true || failedDisplays.contains(displayID))
            && !suspendedDisplayIDs.contains(displayID)
        {
            if hidden.contains(displayID) {
                suspendedDisplayIDs.insert(displayID)
                // A suspension that never landed is sent again; an acknowledged one stands.
                if failedDisplays.contains(displayID) { pendingDisplays.insert(displayID) }
            } else {
                pendingDisplays.insert(displayID)
            }
        }

        // A wake or unlock may also reveal a display that was suspended on its own.
        // Adopt both decisions in this evaluation: no later window event is guaranteed.
        if presentation != globalPresentation {
            globalPresentation = presentation
            AppLog.info("presentation \(presentation.logLabel)")
        }
        adoptAudio()
        adopt(quality: quality)
        // Resume once both visibility and the Space snapshot allow it. Delay suspension so a
        // brief occlusion or a Mission Control pass does not freeze a visible wallpaper, and
        // a covered desktop's mute or lower volume so it does not cut the sound.
        let revealed = suspendedDisplayIDs.subtracting(hidden)
        let newlyHidden = hidden.subtracting(suspendedDisplayIDs)
        if !revealed.isEmpty {
            suspendedDisplayIDs.subtract(revealed)
            pendingDisplays.formUnion(revealed)
            AppLog.info("presentation resumed for displays \(revealed.sorted())")
        }
        guard !newlyHidden.isEmpty || coversSound else {
            deliverPending()
            return
        }
        guard occlusionSettleDelay > .zero else {
            if coversSound { coverSound() }
            commitHidden(newlyHidden)
            return
        }
        settle = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: self.occlusionSettleDelay) } catch { return }
            guard !Task.isCancelled else { return }
            let settled = self.currentSurfaces()
            if coversSound, self.soundCoverage(settled) == true { self.coverSound() }
            let stillHidden = Set(settled.filter { !$0.isVisible }.map(\.displayID))
            self.commitHidden(newlyHidden.intersection(stillHidden))
        }
        deliverPending()
    }

    /// Takes the audio decisions as they stand now, the mute and then the gain, and logs each
    /// that changed. Delivery follows from `deliverPending()`.
    private func adoptAudio() {
        let audio = resolvedAudioSuppressed()
        if audio != isAudioSuppressed {
            isAudioSuppressed = audio
            AppLog.info("wallpaper audio \(audio ? "suppressed" : "restored")")
        }
        let gain = resolvedAudioGain()
        if gain != audioGain {
            audioGain = gain
            AppLog.info(gain < 1
                ? "wallpaper volume reduced to \(Int((gain * 100).rounded()))%"
                : "wallpaper volume restored")
        }
    }

    private func resolvedPresentation() -> GlobalPresentation {
        var strongest = GlobalPresentation.running
        if displaysAsleep {
            strongest = max(strongest, displaySleepAction() == .stop ? .unloaded : .suspended)
        }
        // Another session on the screens hides every display as a lock does.
        if sessionLocked || !sessionOnConsole {
            strongest = max(strongest, .suspended)
        }
        let rules = appRuleActions()
        if rules.contains(.stop) {
            strongest = max(strongest, .unloaded)
        } else if rules.contains(.pause) {
            strongest = max(strongest, .suspended)
        }
        if otherAudioActive(), otherAudioAction() == .pause {
            strongest = max(strongest, .suspended)
        }
        return strongest
    }

    /// Whether desktop-level windows should be ordered out of WindowServer: always while the
    /// desktop cannot be seen at all (displays asleep, screen locked, or another user session has
    /// the console), and additionally whenever any global rule pauses or stops presentation while
    /// Screen Time compatibility mode is enabled.
    private func resolvedDesktopWindowsHidden(presentation: GlobalPresentation) -> Bool {
        if displaysAsleep || sessionLocked || !sessionOnConsole { return true }
        return hidesWindowsForScreenTime() && presentation != .running
    }

    /// The user's mute holds on its own; the rules, a covered desktop and other-app audio each hold
    /// too, so turning the user's mute off while one of them still applies keeps the wallpapers
    /// silent.
    private func resolvedAudioSuppressed() -> Bool {
        if userMuted() { return true }
        if appRuleActions().contains(.mute) { return true }
        // Pause holds the silence of a desktop that was already covered while its covered
        // displays wait out the settle, instead of letting the sound out for that second.
        if isDesktopCoveredForSound, [.mute, .pause].contains(desktopCoveredAction()) { return true }
        return otherAudioActive() && otherAudioAction() == .mute
    }

    /// Other-app audio and a covered desktop turn wallpapers down, each only when that is the
    /// choice made for it, and both to the one shared level, so when both hold the volume is not
    /// lowered twice. Mute and Pause act through their own channels at the volume each wallpaper
    /// saved. A level outside 0 to 1 is held to the nearest end, so the bridge is never handed one
    /// it refuses.
    private func resolvedAudioGain() -> Float {
        let forOtherAudio = otherAudioActive() && otherAudioAction() == .reduceVolume
        let forCoveredDesktop = isDesktopCoveredForSound && desktopCoveredAction() == .reduceVolume
        guard forOtherAudio || forCoveredDesktop else { return 1 }
        let level = otherAudioVolume()
        return level.isFinite ? min(max(level, 0), 1) : 1
    }

    /// Takes the conditions' current request as the decision, and says whether it changed.
    @discardableResult
    private func adopt(quality: Set<QualityReduction>) -> Bool {
        guard quality != qualityReductions else { return false }
        qualityReductions = quality
        AppLog.info(quality.isEmpty
            ? "wallpaper quality restored"
            : "wallpaper quality reduced for \(quality.sorted().map(\.logLabel).joined(separator: ", "))")
        return true
    }

    private func commitHidden(_ hidden: Set<UInt32>) {
        guard !hidden.isEmpty else {
            deliverPending()
            return
        }
        suspendedDisplayIDs.formUnion(hidden)
        pendingDisplays.formUnion(hidden)
        AppLog.info("presentation suspended for displays \(hidden.sorted())")
        deliverPending()
    }

    private func deliverPending() {
        guard !deliveryInFlight else { return }
        // The global condition is the coarser one, so it goes first. Audio (a mute before
        // the gain, its release after a lower one) and quality follow, then per-display
        // occlusion, one acknowledgement at a time.
        if appliedGlobal != globalPresentation {
            let presentation = globalPresentation
            let resumes = isRunning && presentation == .running && appliedGlobal != .running
            deliveryInFlight = true
            applyGlobal(presentation) { [self] result in
                deliveryInFlight = false
                guard case .success = result else {
                    // A failed bridge transaction may have rolled rendering
                    // back. Keep it pending for a later evaluation, and stop
                    // here: retrying now would spin on a rejecting renderer.
                    appliedGlobal = nil
                    return
                }
                appliedGlobal = presentation
                record(presentation != .running, for: RuntimeSurfaceKey(kind: .desktopScene, displayID: 0))
                if resumes { onResumed?() }
                // Deliveries are serialized, so the rest of the queue — and any
                // decision that changed while this one was in flight — follows
                // the acknowledgement.
                deliverPending()
            }
            return
        }
        // A mute goes before a new gain, and its release waits for any gain that could be louder
        // than the decision, so sound never plays for a moment above it (Mute to Reduce volume,
        // say). A gain the bridge refused is unknown, so the release waits for it unless the
        // decision is full volume, which no gain exceeds.
        let releasesMute = appliedAudio != isAudioSuppressed && !isAudioSuppressed
        let gainNoLouder = appliedAudioGain.map { $0 <= audioGain } ?? (audioGain >= 1)
        if appliedAudio != isAudioSuppressed, !releasesMute || gainNoLouder {
            deliverAudioSuppression()
            return
        }
        if appliedAudioGain != audioGain {
            let gain = audioGain
            deliveryInFlight = true
            applyAudioGain(gain) { [self] result in
                deliveryInFlight = false
                guard case .success = result else {
                    // Kept pending like the others: a later evaluation sends it again.
                    appliedAudioGain = nil
                    return
                }
                appliedAudioGain = gain
                deliverPending()
            }
            return
        }
        if appliedAudio != isAudioSuppressed {
            deliverAudioSuppression()
            return
        }
        if appliedQuality != qualityReductions {
            let reductions = qualityReductions
            deliveryInFlight = true
            applyQuality(reductions) { [self] result in
                deliveryInFlight = false
                guard case .success = result else {
                    // Kept pending like the others: a later evaluation sends it again.
                    appliedQuality = nil
                    return
                }
                appliedQuality = reductions
                deliverPending()
            }
            return
        }
        for displayID in pendingDisplays.sorted() {
            let target = suspendedDisplayIDs.contains(displayID)
            guard appliedDisplays[displayID] != target else {
                pendingDisplays.remove(displayID)
                continue
            }
            // A display never told anything was presenting; one whose last delivery
            // failed may have been suspended, so its resume counts.
            let resumes = isRunning && !target
                && (appliedDisplays[displayID] == true || failedDisplays.contains(displayID))
            deliveryInFlight = true
            applyDisplay(displayID, target) { [self] result in
                deliveryInFlight = false
                guard case .success = result else {
                    // Leave it pending. Retrying here would spin on a renderer
                    // that keeps rejecting the transition.
                    appliedDisplays[displayID] = nil
                    failedDisplays.insert(displayID)
                    return
                }
                appliedDisplays[displayID] = target
                failedDisplays.remove(displayID)
                record(target, for: RuntimeSurfaceKey(kind: .desktopScene, displayID: displayID))
                if resumes { onResumed?() }
                // The decision may have changed while this one was in flight,
                // in which case the display stays pending and is sent again.
                if appliedDisplays[displayID] == suspendedDisplayIDs.contains(displayID) {
                    pendingDisplays.remove(displayID)
                }
                deliverPending()
            }
            return
        }
    }

    private func deliverAudioSuppression() {
        let suppressed = isAudioSuppressed
        deliveryInFlight = true
        applyAudio(suppressed) { [self] result in
            deliveryInFlight = false
            guard case .success = result else {
                appliedAudio = nil
                return
            }
            appliedAudio = suppressed
            deliverPending()
        }
    }

    private func record(_ suspended: Bool, for surface: RuntimeSurfaceKey) {
        counters.record(suspended ? .presentationSuspended : .presentationResumed, for: surface)
    }
}

/// The hosts that draw the bridge's committed wallpapers in windows of their own.
///
/// Presentation, global and per display, is folded into the `paused` of every
/// descriptor these hosts are given, but committing it returns no snapshot. A
/// host that read its descriptors while a change held (a snapshot applied under
/// a covered desktop, the status menu opening, the charger being plugged in)
/// keeps that paused reading after the change ends, and nothing else tells it.
/// Whoever delivers a presentation change to the bridge calls `reconcile()`
/// afterwards, once the bridge has committed it or failed to, so every host
/// reads again.
@MainActor
struct WallpaperHosts {
    var web: WebWallpaperHost?
    var native: NativeVideoWallpaperHost?
    var stillImageSpan: DisplaySpanStillImageHost? = nil

    func reconcile() {
        if let stillImageSpan { stillImageSpan.reconcile() } else { web?.reconcile() }
        native?.reconcile()
    }
}
