import XCTest
@testable import WallpaperMachine

/// Background rendering of wallpaper stills over a fake renderer: nothing is drawn before the user
/// allows it, one wallpaper at a time and each once, and it stops for a pause, for what holds it
/// and for a wallpaper that brought the app down. Only a temporary folder and temporary defaults are
/// touched.
@MainActor
final class WallpaperStillBakerTests: XCTestCase {
    typealias Baker = WallpaperStillBaker

    private var folder: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("still-baker-" + UUID().uuidString)
        defaults = try TemporaryDefaults.make(for: self).defaults
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    /// What the fake renderer was asked for and how it answers.
    @MainActor
    final class Renderer {
        var rendered: [String] = []
        var failing: Set<String> = []
        /// Scenes that wait here until the test lets them go.
        var gates: [String: AsyncGate] = [:]
        var running = 0
        var mostAtOnce = 0
        let picture: Data

        init() throws {
            picture = try WallpaperStillStore.scaled(try PanelImagePipelineTests.png(width: 320, height: 180), longSide: 320)
        }

        func render(_ id: String) async throws -> Data {
            rendered.append(id)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            defer { running -= 1 }
            if let gate = gates[id] { await gate.wait() }
            try Task.checkCancellation()
            if failing.contains(id) { throw VideoPoster.Failure(reason: "the scene drew a blank frame") }
            return picture
        }
    }

    private struct Rig {
        let baker: Baker
        let stills: WallpaperStillStore
        let renderer: Renderer
    }

    private var wallpapers = ["a", "b", "c"]
    private var hold: Baker.Hold?

    private func rig(renderer: Renderer? = nil) throws -> Rig {
        let folder = folder!
        let stills = WallpaperStillStore(folder: { folder })
        let renderer = try renderer ?? Renderer()
        let baker = Baker(stills: stills, defaults: defaults, center: NotificationCenter(), gap: .zero)
        baker.candidates = { [unowned self] in self.wallpapers }
        baker.hold = { [unowned self] in self.hold }
        baker.render = { try await renderer.render($0) }
        addTeardownBlock { @MainActor in baker.stop() }
        return Rig(baker: baker, stills: stills, renderer: renderer)
    }

    private func waitUntil(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting until \(what)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: Consent

    func testNothingIsRenderedBeforeTheUserAllowsIt() async throws {
        let rig = try rig()
        rig.baker.evaluate()
        await rig.baker.idle()
        XCTAssertNil(rig.baker.status.consent)
        XCTAssertEqual(rig.baker.status.total, 3)
        XCTAssertEqual(rig.baker.status.remaining, 3, "it knows what there is to do, to ask about it")
        XCTAssertFalse(rig.baker.status.isActive)
        XCTAssertTrue(rig.renderer.rendered.isEmpty)

        rig.baker.setConsent(.declined)
        await rig.baker.idle()
        XCTAssertTrue(rig.renderer.rendered.isEmpty, "a refusal renders nothing")
        XCTAssertEqual(Baker(stills: rig.stills, defaults: defaults).status.consent, .declined, "and is remembered")
    }

    func testAllowedItRendersEveryWallpaperOnceInOrderOneAtATime() async throws {
        let rig = try rig()
        rig.baker.setConsent(.allowed)
        XCTAssertTrue(rig.baker.status.isRendering)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "b", "c"])
        XCTAssertEqual(rig.renderer.mostAtOnce, 1, "never two renderers at once")
        for id in wallpapers { XCTAssertNotNil(rig.stills.still(for: id), id) }
        XCTAssertEqual(rig.baker.status.done, 3)
        XCTAssertEqual(rig.baker.status.remaining, 0)
        XCTAssertFalse(rig.baker.status.isRendering)
        XCTAssertFalse(rig.baker.status.isActive, "nothing left to pause")
        XCTAssertNil(defaults.string(forKey: Baker.inProgressKey), "no wallpaper is left marked as being rendered")

        rig.baker.evaluate()
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered.count, 3, "a wallpaper with a still is not rendered again")
    }

    func testAWallpaperThatHasAStillIsSkippedAndANewOneIsRenderedWhenItArrives() async throws {
        let rig = try rig()
        rig.stills.keepDesktopPoster(rig.renderer.picture, of: "b")
        await rig.stills.settled()
        rig.baker.setConsent(.allowed)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "c"], "the desktop already gave b its still")

        wallpapers.append("d")
        rig.baker.evaluate()
        XCTAssertEqual(rig.baker.status.total, 4)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "c", "d"], "a wallpaper added later is rendered by itself")
        XCTAssertEqual(rig.baker.status.remaining, 0)
    }

    func testAWallpaperThatGivesNoStillIsTriedOnceEvenAcrossLaunches() async throws {
        let rig = try rig()
        rig.renderer.failing = ["b"]
        rig.baker.setConsent(.allowed)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "b", "c"])
        XCTAssertNil(rig.stills.still(for: "b"), "it keeps its preview")
        XCTAssertEqual(rig.baker.status.remaining, 0, "tried counts as done: the user is not left waiting for it")

        let relaunched = try self.rig(renderer: rig.renderer)
        relaunched.baker.evaluate()
        await relaunched.baker.idle()
        XCTAssertEqual(rig.renderer.rendered.count, 3, "not rendered again at the next launch")

        // A wallpaper that left the library is forgotten, so a reinstall is tried afresh.
        wallpapers = ["a", "c"]
        relaunched.baker.evaluate()
        XCTAssertEqual(defaults.stringArray(forKey: Baker.attemptedKey), ["a", "c"])
    }

    // MARK: Pausing and holding

    func testAPauseGivesUpTheWallpaperBeingDrawnAndResumingDrawsItAgain() async throws {
        let rig = try rig()
        let gate = AsyncGate()
        rig.renderer.gates["b"] = gate
        rig.baker.setConsent(.allowed)
        try await waitUntil("b is being drawn") { rig.renderer.rendered == ["a", "b"] }

        rig.baker.setPaused(true)
        XCTAssertTrue(rig.baker.status.isPaused)
        XCTAssertFalse(rig.baker.status.isRendering)
        XCTAssertTrue(rig.baker.status.isUnfinished, "its progress stays on show, with the button that resumes it")
        gate.open()
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "b"], "nothing more is started while paused")
        XCTAssertNil(rig.stills.still(for: "b"), "a wallpaper given up half-way keeps no still")
        XCTAssertEqual(rig.baker.status.done, 1)
        XCTAssertNil(defaults.string(forKey: Baker.inProgressKey), "given up cleanly, not as a crash")
        XCTAssertTrue(Baker(stills: rig.stills, defaults: defaults).status.isPaused, "the pause outlives a launch")

        rig.renderer.gates = [:]
        rig.baker.setPaused(false)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "b", "b", "c"], "b was not counted as tried")
        XCTAssertNotNil(rig.stills.still(for: "b"))
        XCTAssertEqual(rig.renderer.mostAtOnce, 1)
    }

    func testItWaitsWhileSomethingHoldsItAndGoesOnAfterwards() async throws {
        let rig = try rig()
        hold = .battery
        rig.baker.setConsent(.allowed)
        await rig.baker.idle()
        XCTAssertTrue(rig.renderer.rendered.isEmpty, "nothing is drawn on battery")
        XCTAssertEqual(rig.baker.status.hold, .battery, "and the status says what it waits for")
        XCTAssertTrue(rig.baker.status.isActive)
        XCTAssertFalse(rig.baker.status.isRendering)
        XCTAssertFalse(rig.baker.status.isPaused, "waiting is not the user's pause")

        hold = nil
        rig.baker.evaluate()
        XCTAssertNil(rig.baker.status.hold)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "b", "c"])
    }

    func testWhatTheSystemHoldsItForIsNamedByWhatTheUserCanDoMostAbout() {
        XCTAssertNil(Baker.Hold.system(onBattery: false, lowPowerMode: false, thermalState: .nominal))
        XCTAssertNil(Baker.Hold.system(onBattery: false, lowPowerMode: false, thermalState: .fair))
        XCTAssertEqual(Baker.Hold.system(onBattery: true, lowPowerMode: true, thermalState: .critical), .battery)
        XCTAssertEqual(Baker.Hold.system(onBattery: false, lowPowerMode: true, thermalState: .serious), .lowPowerMode)
        XCTAssertEqual(Baker.Hold.system(onBattery: false, lowPowerMode: false, thermalState: .serious), .heat)
        XCTAssertEqual(Baker.Hold.system(onBattery: false, lowPowerMode: false, thermalState: .critical), .heat)
        XCTAssertEqual(
            Baker.Hold.system(onBattery: true, lowPowerMode: true, thermalState: .critical, wallpapersPaused: true),
            .wallpapersPaused, "the user's own Pause comes first: undoing it is one click")
    }

    func testAWallpaperThatCouldNotEvenBeStartedIsLeftForTheNextLaunchNotCountedAsTried() async throws {
        let rig = try rig()
        var unavailable: Set<String> = ["a", "b"]
        rig.baker.render = { id in
            if unavailable.contains(id) {
                rig.renderer.rendered.append("!" + id)
                throw Baker.NotNow(reason: "the shared scene resources are not installed")
            }
            return try await rig.renderer.render(id)
        }
        rig.baker.setConsent(.allowed)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["!a", "!b", "c"], "each is asked once in a run, not in a loop")
        XCTAssertEqual(defaults.stringArray(forKey: Baker.attemptedKey), ["c"], "nothing was learned about a and b")
        XCTAssertFalse(rig.baker.status.isRendering)
        XCTAssertEqual(rig.baker.status.remaining, 0, "nothing more can be done in this run")
        XCTAssertEqual([rig.baker.status.done, rig.baker.status.postponed], [1, 2], "and two are not called done")

        unavailable = []
        let relaunched = try self.rig(renderer: rig.renderer)
        relaunched.baker.evaluate()
        await relaunched.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["!a", "!b", "c", "a", "b"], "the next launch tries them")
    }

    func testARendererThatGivesUpByItselfDoesNotStopTheWallpapersAfterIt() async throws {
        let rig = try rig()
        rig.baker.render = { id in
            if id == "a" { throw CancellationError() }
            return try await rig.renderer.render(id)
        }
        rig.baker.setConsent(.allowed)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["b", "c"], "nobody paused or held the rendering, so it went on")
        XCTAssertEqual(defaults.stringArray(forKey: Baker.attemptedKey), ["b", "c"], "nothing was learned about a")
        XCTAssertFalse(rig.baker.status.isRendering)
        XCTAssertNil(defaults.string(forKey: Baker.inProgressKey))
    }

    // MARK: The crash guard

    func testAWallpaperLeftMarkedAsBeingRenderedIsSkippedAndRenderingStaysPaused() async throws {
        defaults.set(Baker.Consent.allowed.rawValue, forKey: Baker.consentKey)
        defaults.set("b", forKey: Baker.inProgressKey)
        let rig = try rig()
        XCTAssertTrue(rig.baker.status.isPaused, "the last run ended while b was drawn: nothing starts by itself")
        XCTAssertNil(defaults.string(forKey: Baker.inProgressKey))
        rig.baker.evaluate()
        await rig.baker.idle()
        XCTAssertTrue(rig.renderer.rendered.isEmpty)
        XCTAssertEqual(rig.baker.status.done, 1, "b counts as tried")

        rig.baker.setPaused(false)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "c"], "the wallpaper that may have brought the app down is not drawn again")
    }

    func testTheWallpaperBeingDrawnIsWrittenDownFirstAndQuittingClearsIt() async throws {
        let rig = try rig()
        let gate = AsyncGate()
        rig.renderer.gates["a"] = gate
        rig.baker.setConsent(.allowed)
        try await waitUntil("a is being drawn") { rig.renderer.rendered == ["a"] }
        XCTAssertEqual(defaults.string(forKey: Baker.inProgressKey), "a")

        rig.baker.stop()
        XCTAssertNil(defaults.string(forKey: Baker.inProgressKey), "a clean quit is not taken for a crash")
        XCTAssertFalse(rig.baker.status.isRendering)
        gate.open()
        await rig.baker.idle()
        rig.baker.evaluate()
        XCTAssertEqual(rig.renderer.rendered, ["a"], "a stopped baker starts nothing")
        XCTAssertNil(rig.stills.still(for: "a"), "what was being drawn is not kept once the app quits")
        XCTAssertNil(defaults.stringArray(forKey: Baker.attemptedKey), "nor counted as tried")
        XCTAssertFalse(Baker(stills: rig.stills, defaults: defaults).status.isPaused)
    }

    func testAQuitThatWasCalledOffLetsRenderingGoOn() async throws {
        let rig = try rig()
        let gate = AsyncGate()
        rig.renderer.gates["a"] = gate
        rig.baker.setConsent(.allowed)
        try await waitUntil("a is being drawn") { rig.renderer.rendered == ["a"] }
        rig.baker.stop()
        rig.renderer.gates = [:]
        gate.open()

        rig.baker.resume()
        XCTAssertTrue(rig.baker.status.isRendering)
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered, ["a", "a", "b", "c"], "the wallpaper given up for the quit is drawn again")
        XCTAssertEqual(rig.renderer.mostAtOnce, 1, "after the one given up was taken down")
        XCTAssertEqual(rig.baker.status.remaining, 0)
    }

    // MARK: Other changes

    func testAStillKeptFromElsewhereCountsAtOnce() async throws {
        let rig = try rig()
        rig.baker.evaluate()
        XCTAssertEqual(rig.baker.status.done, 0)
        rig.stills.keepDesktopPoster(rig.renderer.picture, of: "c")
        await rig.stills.settled()
        try await waitUntil("the desktop's still is counted") { rig.baker.status.done == 1 }
        XCTAssertTrue(rig.renderer.rendered.isEmpty)
    }

    func testAllowingTakesAPauseOffAndResetForgetsTheAnswerButKeepsTheStills() async throws {
        let rig = try rig()
        rig.baker.setPaused(true)
        rig.baker.setConsent(.allowed)
        XCTAssertFalse(rig.baker.status.isPaused, "turning it on in Settings means go")
        await rig.baker.idle()
        XCTAssertEqual(rig.renderer.rendered.count, 3)

        rig.baker.reset()
        XCTAssertNil(rig.baker.status.consent, "the question is asked again")
        XCTAssertNil(defaults.object(forKey: Baker.consentKey))
        XCTAssertNil(defaults.object(forKey: Baker.attemptedKey))
        XCTAssertEqual(rig.stills.count, 3, "the pictures are a cache, not a setting")
    }

    func testChangesOfTheUsersChoicesAreAnnounced() throws {
        let center = NotificationCenter()
        let folder = folder!
        let baker = Baker(stills: WallpaperStillStore(folder: { folder }), defaults: defaults, center: center)
        var announced = 0
        let observer = center.addObserver(forName: Baker.didChangeNotification, object: baker, queue: nil) { _ in announced += 1 }
        defer { center.removeObserver(observer) }
        baker.setConsent(.declined)
        baker.setPaused(true)
        baker.setPaused(true)
        baker.reset()
        XCTAssertEqual(announced, 3, "an unchanged pause announces nothing")
    }

    func testTheEstimateIsInWholeMinutesAndNeverNone() {
        XCTAssertEqual(Baker.estimatedMinutes(wallpapers: 0), 1)
        XCTAssertEqual(Baker.estimatedMinutes(wallpapers: 1), 1)
        XCTAssertEqual(Baker.estimatedMinutes(wallpapers: 77), 8)
        XCTAssertEqual(Baker.estimatedMinutes(wallpapers: 92), 10)
    }
}
