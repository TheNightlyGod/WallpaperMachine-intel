import XCTest
@testable import WallpaperMachine

@MainActor
final class WallpaperUsageStoreTests: XCTestCase {
    private var root: URL!
    private var previousHome: String?

    override func setUpWithError() throws {
        try super.setUpWithError()
        previousHome = ProcessInfo.processInfo.environment["WALLPAPER_MACHINE_HOME"]
        root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("WALLPAPER_MACHINE_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        if let previousHome { setenv("WALLPAPER_MACHINE_HOME", previousHome, 1) } else { unsetenv("WALLPAPER_MACHINE_HOME") }
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    private var statsFile: URL {
        root.appendingPathComponent("UsageStats.json")
    }

    // MARK: Store behavior

    func testActivationsAndActiveDurationAccumulateAndSurviveRelaunch() {
        var clock: TimeInterval = 1_000
        let store = WallpaperUsageStore(file: statsFile, now: { clock })

        store.recordActivations(["a"])
        store.syncActive(["a"], tracking: true)
        clock += 125
        XCTAssertEqual(store.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 125))
        XCTAssertTrue(store.isTracking("a"))

        // Switch from a to b: commits a's 125s and starts timing b.
        store.syncActive(["b"], tracking: true)
        store.recordActivations(["b"])
        clock += 300
        store.stop()

        let reloaded = WallpaperUsageStore(file: statsFile, now: { clock })
        XCTAssertEqual(reloaded.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 125))
        XCTAssertEqual(reloaded.stats(for: "b"), WallpaperUsageStats(useCount: 1, totalSeconds: 300))
        XCTAssertEqual(reloaded.stats(for: "never"), WallpaperUsageStats())
        XCTAssertFalse(reloaded.isTracking("a"))
        XCTAssertFalse(reloaded.isTracking("b"))
    }

    func testSeedInitialActiveSeedsUnrecordedWallpapersOnceWithoutInflatingAcrossRelaunch() {
        var clock: TimeInterval = 500
        let first = WallpaperUsageStore(file: statsFile, now: { clock })
        first.seedInitialActive(["a"])
        first.syncActive(["a"], tracking: true)
        clock += 90
        first.stop()
        XCTAssertEqual(first.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 90))

        // Relaunch with the same wallpaper still on screen: count stays 1, duration continues.
        clock += 600
        let relaunched = WallpaperUsageStore(file: statsFile, now: { clock })
        relaunched.seedInitialActive(["a"])
        relaunched.syncActive(["a"], tracking: true)
        clock += 60
        relaunched.stop()
        XCTAssertEqual(relaunched.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 150))
    }

    func testPausedOrUnattendedTimeIsNotCountedAndFlushesPreviousProgress() {
        var clock: TimeInterval = 100
        let store = WallpaperUsageStore(file: statsFile, now: { clock })
        store.recordActivations(["a"])
        store.syncActive(["a"], tracking: true)

        clock += 180
        // Displays sleep / screen locks / playback pauses.
        store.syncActive(["a"], tracking: false, flushIfStopped: true)
        XCTAssertFalse(store.isTracking("a"))
        XCTAssertEqual(
            WallpaperUsageStore(file: statsFile).stats(for: "a"),
            WallpaperUsageStats(useCount: 1, totalSeconds: 180),
            "stopping flushes elapsed duration immediately")

        // Eight hours pass while asleep or paused.
        clock += 28_800
        XCTAssertEqual(store.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 180))

        // Wake / unlock / resume.
        store.syncActive(["a"], tracking: true)
        clock += 120
        XCTAssertEqual(store.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 300))
    }

    func testMultipleWallpapersActiveSimultaneouslyTrackIndependentlyAndSameWallpaperCountsOnce() {
        var clock: TimeInterval = 0
        let store = WallpaperUsageStore(file: statsFile, now: { clock })
        store.recordActivations(["a", "b"])
        store.syncActive(["a", "b"], tracking: true)
        clock += 100

        // Switching display 2 from b to a leaves only a in the active set; a's timer stays uninterrupted.
        store.syncActive(["a"], tracking: true)
        clock += 50
        store.stop()

        XCTAssertEqual(store.stats(for: "a"), WallpaperUsageStats(useCount: 1, totalSeconds: 150))
        XCTAssertEqual(store.stats(for: "b"), WallpaperUsageStats(useCount: 1, totalSeconds: 100))
    }

    func testCommitElapsedBumpsRevisionAndRespectsSaveInterval() {
        var clock: TimeInterval = 1_000
        let store = WallpaperUsageStore(file: statsFile, now: { clock })
        store.recordActivations(["a"])
        store.syncActive(["a"], tracking: true)
        let beforeRevision = store.revision

        clock += 60
        store.commitElapsed(flushIfDue: true)
        XCTAssertGreaterThan(store.revision, beforeRevision)
        XCTAssertEqual(store.stats(for: "a").totalSeconds, 60)
        // Within saveInterval of the activation save, disk still holds 0s until interval elapses.
        XCTAssertEqual(WallpaperUsageStore(file: statsFile).stats(for: "a").totalSeconds, 0)

        clock += WallpaperUsageStore.saveInterval
        store.commitElapsed(flushIfDue: true)
        XCTAssertEqual(
            WallpaperUsageStore(file: statsFile).stats(for: "a").totalSeconds,
            60 + WallpaperUsageStore.saveInterval)
    }

    func testForgetRemovesStoredAndActiveUsageAndPersists() {
        var clock: TimeInterval = 10
        let store = WallpaperUsageStore(file: statsFile, now: { clock })
        store.recordActivations(["a", "b"])
        store.syncActive(["a", "b"], tracking: true)
        clock += 45

        store.forget(["a"])
        XCTAssertEqual(store.stats(for: "a"), WallpaperUsageStats())
        XCTAssertFalse(store.isTracking("a"))
        XCTAssertTrue(store.isTracking("b"))

        store.stop()
        let reloaded = WallpaperUsageStore(file: statsFile)
        XCTAssertEqual(reloaded.stats(for: "a"), WallpaperUsageStats())
        XCTAssertEqual(reloaded.stats(for: "b"), WallpaperUsageStats(useCount: 1, totalSeconds: 45))
    }

    func testCorruptFileStartsEmptyAndNegativeValuesAreSanitized() throws {
        try Data("not-json".utf8).write(to: statsFile)
        let broken = WallpaperUsageStore(file: statsFile)
        XCTAssertTrue(broken.entries.isEmpty)

        try Data(#"{"a":{"useCount":-3,"totalSeconds":-10},"b":{"useCount":2,"totalSeconds":120},"":{"useCount":5,"totalSeconds":5}}"#.utf8)
            .write(to: statsFile)
        let sanitized = WallpaperUsageStore(file: statsFile)
        XCTAssertNil(sanitized.entries["a"], "negative-only entry sanitizes to zero and is pruned")
        XCTAssertNil(sanitized.entries[""], "empty keys are dropped")
        XCTAssertEqual(sanitized.stats(for: "b"), WallpaperUsageStats(useCount: 2, totalSeconds: 120))
    }

    // MARK: BridgeStore integration

    func testBridgeStoreCountsSwitchesNotReapplyOrReloadAndSingleCountsApplyEverywhere() async throws {
        let bridge = DisplayTransferTestBridge(noPointer: .init())
        bridge.playbackState = .playing
        try bridge.installProjects(in: root.appendingPathComponent("Library"))
        var clock: TimeInterval = 1_000
        let usage = WallpaperUsageStore(file: statsFile, now: { clock })
        let store = BridgeStore(bridge: bridge, usage: usage)

        // Bootstrap seeds already-active displays (a on primary, b on secondary) to 1 use each.
        try await store.bootstrapAsync()
        XCTAssertEqual(usage.stats(for: "a").useCount, 1)
        XCTAssertEqual(usage.stats(for: "b").useCount, 1)
        XCTAssertEqual(usage.stats(for: "c").useCount, 0)

        // 120s pass with a & b playing.
        clock += 120
        XCTAssertEqual(usage.stats(for: "a").totalSeconds, 120)
        XCTAssertEqual(usage.stats(for: "b").totalSeconds, 120)

        // Reapply and update reload do NOT increment useCount.
        try await store.reapplyWallpaperAsync(id: "a", displayId: "primary")
        XCTAssertEqual(usage.stats(for: "a").useCount, 1)

        try await store.reloadWallpaperAsync(id: "a", displayId: "primary")
        XCTAssertEqual(usage.stats(for: "a").useCount, 1)

        // Switch primary from a to c: c becomes 1 use; a stops timing at 120s.
        try await store.activateWallpaperAsync(id: "c", displayId: "primary", origin: .user)
        XCTAssertEqual(usage.stats(for: "c").useCount, 1)
        XCTAssertFalse(usage.isTracking("a"))
        XCTAssertTrue(usage.isTracking("c"))

        // Switch primary back to a: a increments to 2 uses.
        clock += 60
        try await store.activateWallpaperAsync(id: "a", displayId: "primary", origin: .user)
        XCTAssertEqual(usage.stats(for: "a").useCount, 2)
        XCTAssertEqual(usage.stats(for: "c"), WallpaperUsageStats(useCount: 1, totalSeconds: 60))

        // Apply c to all displays (2 monitors): c increments by 1 (not 2), becoming 2.
        clock += 30
        try await store.activateWallpaperEverywhereAsync(id: "c")
        XCTAssertEqual(usage.stats(for: "c").useCount, 2)

        // While c is on both monitors, wall-clock duration counts once (not doubled).
        clock += 90
        XCTAssertEqual(usage.stats(for: "c"), WallpaperUsageStats(useCount: 2, totalSeconds: 150))

        // Deleting c forgets its usage stats.
        try await store.deleteWallpaperAsync(id: "c")
        XCTAssertEqual(usage.stats(for: "c"), WallpaperUsageStats())

        // A wallpaper held back after a crash does not accumulate active duration while held.
        bridge.assignments = ["primary": "a"]
        bridge.held = ["a"]
        try await store.refreshAllAsync()
        let frozenDuration = usage.stats(for: "a").totalSeconds
        clock += 600
        XCTAssertFalse(usage.isTracking("a"))
        XCTAssertEqual(usage.stats(for: "a").totalSeconds, frozenDuration)
    }
}
