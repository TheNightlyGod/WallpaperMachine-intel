import AppKit
import XCTest

@testable import WallpaperMachine

/// How the native video host plays one clip across the displays of a span. Displays offered one
/// wallpaper under one admission key form a group: one of them, the leader, opens the clip's
/// player, and every other display of the group follows it with a layer of its own on that
/// player. The tables pin which display leads and when each display opens, what a follower
/// reports while its group is paused or hidden, what a failure takes down with it, and what
/// turning span off or moving the group's sound leaves behind. Every row runs a host of its own
/// over fake surfaces on four displays side by side.
@MainActor
final class NativeVideoWallpaperHostSpanTests: XCTestCase {
    /// A wallpaper and the admission key it is offered under.
    private struct Clip {
        let id: String
        let key: UInt64

        static let a = Clip(id: "a", key: 1)
        static let b = Clip(id: "b", key: 2)
        /// Clip a's wallpaper under another admission key, as after a change to a setting the key covers.
        static let aOtherKey = Clip(id: "a", key: 3)
    }

    /// What the bridge offers one display.
    private struct Offer {
        let display: UInt32
        let clip: Clip
        /// The display the offer is heard from.
        let heardFrom: UInt32
        let paused: Bool

        init(_ display: UInt32, _ clip: Clip = .a, heardFrom: UInt32 = 1, paused: Bool = false) {
            self.display = display
            self.clip = clip
            self.heardFrom = heardFrom
            self.paused = paused
        }

        var bridged: BridgeNativeVideoWallpaper {
            BridgeNativeVideoWallpaper(
                displayId: display, startupRevision: 1, audioSourceDisplayId: heardFrom, wallpaperId: clip.id,
                title: "Clip", mediaPath: "/tmp/does-not-need-to-exist/\(clip.id).mp4", admissionKey: clip.key,
                framing: BridgeFraming(panX: 0.5, panY: 0.5), paused: paused, volume: 1, muted: false,
                scalingMode: .fill, scalingFactor: 1, engineOptions: BridgeSnapshotFixtures.engineOptionValues(),
                lutPath: nil, borderColor: nil)
        }
    }

    /// What the host built, in order, and how the next surfaces it builds start.
    @MainActor
    private final class Log {
        var leaderReady = true
        var followerReady = true
        /// A leader lends its player to a follower. When it cannot, each display plays one of its own.
        var lendsPlayer = true
        /// `open 2` for a surface opened on display 2, `follow 1←2 over 1,2` for a follower attached on
        /// display 1 to display 2's player, with the displays the leader's layout spanned as it attached,
        /// and `cannot follow …` when the leader lent no player.
        private(set) var made: [String] = []
        private(set) var surfaces: [(name: String, surface: FakeSpanVideoSurface)] = []
        /// The files the host read before it opened a display.
        var reads: [String] = []

        func record(_ name: String, _ surface: FakeSpanVideoSurface?) {
            guard let surface else {
                made.append("cannot " + name)
                return
            }
            made.append(name)
            surfaces.append((name, surface))
        }

        /// The surfaces stopped so far, named as they were built, in the order they were built.
        var stopped: [String] { surfaces.filter { $0.surface.stopped }.map { $0.name } }

        /// The displays each live surface spans, by the display it is on.
        var spanning: [UInt32: [UInt32]] {
            var spans: [UInt32: [UInt32]] = [:]
            for (_, surface) in surfaces where !surface.stopped {
                if let displays = surface.spanDisplays { spans[surface.displayID] = displays.map(\.id) }
            }
            return spans
        }

        func surface(on display: UInt32) -> FakeSpanVideoSurface? {
            surfaces.last { $0.surface.displayID == display && !$0.surface.stopped }?.surface
        }
    }

    /// What a pass leaves: follower display to leader display, what it built and stopped, the
    /// displays each live surface spans and the files it read.
    private struct Outcome: Equatable {
        let leaders: [UInt32: UInt32]
        let made: [String]
        var stopped: [String] = []
        let spanning: [UInt32: [UInt32]]
        let reads: [String]
    }

    /// A pass over `offers`, after a pass over `before` that set the scene.
    private struct Pass {
        let name: String
        var before: [Offer] = []
        var spanBefore = true
        let offers: [Offer]
        var span = true
        var lendsPlayer = true
        let outcome: Outcome
    }

    private static let passes: [Pass] = [
        Pass(name: "the display the group is heard from leads, and opens first",
             offers: [Offer(1, heardFrom: 2), Offer(2, heardFrom: 2)],
             outcome: Outcome(leaders: [1: 2], made: ["open 2", "follow 1←2 over 1,2"], spanning: [2: [1, 2]],
                              reads: ["a.mp4"])),
        Pass(name: "a group heard from a display outside it is led by its lowest display",
             offers: [Offer(1, heardFrom: 3), Offer(2, heardFrom: 3), Offer(3, .b, heardFrom: 3)],
             outcome: Outcome(leaders: [2: 1], made: ["open 1", "open 3", "follow 2←1 over 1,2"],
                              spanning: [1: [1, 2]], reads: ["a.mp4", "b.mp4"])),
        Pass(name: "a group heard from two of its displays is led by its lowest display",
             offers: [Offer(1, heardFrom: 1), Offer(2, heardFrom: 2)],
             outcome: Outcome(leaders: [2: 1], made: ["open 1", "follow 2←1 over 1,2"], spanning: [1: [1, 2]],
                              reads: ["a.mp4"])),
        Pass(name: "a display already playing the clip on its own leads",
             before: [Offer(2, heardFrom: 2)], offers: [Offer(1, heardFrom: 1), Offer(2, heardFrom: 2)],
             outcome: Outcome(leaders: [1: 2], made: ["follow 1←2 over 1,2"], spanning: [2: [1, 2]], reads: [])),
        Pass(name: "a display that follows does not lead",
             before: [Offer(1, heardFrom: 2), Offer(2, heardFrom: 2)],
             offers: [Offer(1, heardFrom: 1), Offer(2, heardFrom: 2)],
             outcome: Outcome(leaders: [1: 2], made: [], spanning: [2: [1, 2]], reads: [])),
        Pass(name: "every display of a group of three follows the one leader",
             offers: [Offer(1, heardFrom: 2), Offer(2, heardFrom: 2), Offer(3, heardFrom: 2)],
             outcome: Outcome(leaders: [1: 2, 3: 2],
                              made: ["open 2", "follow 1←2 over 1,2,3", "follow 3←2 over 1,2,3"],
                              spanning: [2: [1, 2, 3]], reads: ["a.mp4"])),
        Pass(name: "each group has a leader of its own, and every leader opens before any follower",
             offers: [Offer(1), Offer(2), Offer(3, .b, heardFrom: 4), Offer(4, .b, heardFrom: 4)],
             outcome: Outcome(leaders: [2: 1, 3: 4],
                              made: ["open 1", "open 4", "follow 2←1 over 1,2", "follow 3←4 over 3,4"],
                              spanning: [1: [1, 2], 4: [3, 4]], reads: ["a.mp4", "b.mp4"])),
        Pass(name: "the same wallpaper under another admission key is another group",
             offers: [Offer(1), Offer(2, .aOtherKey)],
             outcome: Outcome(leaders: [:], made: ["open 1", "open 2"], spanning: [:], reads: ["a.mp4", "a.mp4"])),
        Pass(name: "with span off every display opens on its own",
             offers: [Offer(1), Offer(2)], span: false,
             outcome: Outcome(leaders: [:], made: ["open 1", "open 2"], spanning: [:], reads: ["a.mp4"])),
        Pass(name: "turning span off closes the follower, and each display plays on its own",
             before: [Offer(1), Offer(2)], offers: [Offer(1), Offer(2)], span: false,
             outcome: Outcome(leaders: [:], made: ["open 2"], stopped: ["follow 2←1 over 1,2"], spanning: [:],
                              reads: [])),
        Pass(name: "turning span on makes a display that plays on its own follow",
             before: [Offer(1), Offer(2)], spanBefore: false, offers: [Offer(1), Offer(2)],
             outcome: Outcome(leaders: [2: 1], made: ["follow 2←1 over 1,2"], stopped: ["open 2"],
                              spanning: [1: [1, 2]], reads: [])),
        Pass(name: "moving the sound to a follower makes it the leader",
             before: [Offer(1), Offer(2)], offers: [Offer(1, heardFrom: 2), Offer(2, heardFrom: 2)],
             outcome: Outcome(leaders: [1: 2], made: ["open 2", "follow 1←2 over 1,2"],
                              stopped: ["open 1", "follow 2←1 over 1,2"], spanning: [2: [1, 2]], reads: [])),
        Pass(name: "a display that leaves the group closes its follower and opens its own",
             before: [Offer(1), Offer(2), Offer(3)], offers: [Offer(1), Offer(2), Offer(3, .b, heardFrom: 3)],
             outcome: Outcome(leaders: [2: 1], made: ["open 3"], stopped: ["follow 3←1 over 1,2,3"],
                              spanning: [1: [1, 2]], reads: ["b.mp4"])),
        Pass(name: "a leader that cannot lend its player leaves each display its own, spanning the group",
             offers: [Offer(1), Offer(2)], lendsPlayer: false,
             outcome: Outcome(leaders: [:], made: ["open 1", "cannot follow 2←1 over 1,2", "open 2"],
                              spanning: [1: [1, 2], 2: [1, 2]], reads: ["a.mp4"])),
    ]

    /// What cannot be seen while display 2 attaches to display 1's player.
    private enum Hidden {
        case nothing, leaderDisplay, followerDisplay, everyDisplay

        @MainActor func hide(on host: NativeVideoWallpaperHost) {
            switch self {
            case .nothing: break
            case .leaderDisplay: host.setPresentationSuspended(true, forDisplay: 1)
            case .followerDisplay: host.setPresentationSuspended(true, forDisplay: 2)
            case .everyDisplay: host.setPresentationSuspended(true)
            }
        }
    }

    /// The follower's phase as it attaches and after its leader's first picture, for whether each
    /// surface had a picture when it was built, which displays' offers are paused and what is hidden.
    private static let readiness: [(leaderReady: Bool, followerReady: Bool, paused: Set<UInt32>, hidden: Hidden,
                                    attached: HostWallpaperState.Phase, afterLeader: HostWallpaperState.Phase)] = [
        (true, true, [], .nothing, .ready, .ready),
        (false, true, [], .nothing, .ready, .ready),
        (true, false, [], .nothing, .loading, .loading),
        (true, false, [1], .nothing, .loading, .loading),
        (true, false, [2], .nothing, .loading, .loading),
        (true, false, [1, 2], .nothing, .ready, .ready),
        (true, false, [], .leaderDisplay, .loading, .loading),
        (true, false, [1], .leaderDisplay, .loading, .loading),
        (true, false, [2], .leaderDisplay, .loading, .loading),
        (true, false, [1, 2], .leaderDisplay, .ready, .ready),
        (true, false, [], .followerDisplay, .ready, .ready),
        (true, false, [1], .followerDisplay, .ready, .ready),
        (true, false, [2], .followerDisplay, .ready, .ready),
        (true, false, [1, 2], .followerDisplay, .ready, .ready),
        (true, false, [], .everyDisplay, .ready, .ready),
        (true, false, [1], .everyDisplay, .ready, .ready),
        (true, false, [2], .everyDisplay, .ready, .ready),
        (true, false, [1, 2], .everyDisplay, .ready, .ready),
        (false, false, [], .nothing, .loading, .loading),
        (false, false, [1], .nothing, .loading, .loading),
        (false, false, [2], .nothing, .loading, .loading),
        (false, false, [1, 2], .nothing, .loading, .ready),
        (false, false, [], .leaderDisplay, .loading, .loading),
        (false, false, [1], .leaderDisplay, .loading, .loading),
        (false, false, [2], .leaderDisplay, .loading, .loading),
        (false, false, [1, 2], .leaderDisplay, .loading, .ready),
        (false, false, [], .followerDisplay, .loading, .ready),
        (false, false, [1], .followerDisplay, .loading, .ready),
        (false, false, [2], .followerDisplay, .loading, .ready),
        (false, false, [1, 2], .followerDisplay, .loading, .ready),
        (false, false, [], .everyDisplay, .loading, .ready),
        (false, false, [1], .everyDisplay, .loading, .ready),
        (false, false, [2], .everyDisplay, .loading, .ready),
        (false, false, [1, 2], .everyDisplay, .loading, .ready),
    ]

    /// What a failure of one surface of a group of three, led by display 1, leaves: each display's
    /// phase, the followers left and the surfaces stopped.
    private static let failures: [(failing: UInt32, phases: [UInt32: HostWallpaperState.Phase],
                                   leaders: [UInt32: UInt32], stopped: [String])] = [
        (1, [1: .failed, 2: .failed, 3: .failed], [:], ["open 1", "follow 2←1 over 1,2,3", "follow 3←1 over 1,2,3"]),
        (2, [1: .ready, 2: .failed, 3: .ready], [3: 1], ["follow 2←1 over 1,2,3"]),
    ]

    private static let displays: [DisplayConfiguration.Display] = (1...4).map { id in
        DisplayConfiguration.Display(
            id: UInt32(id), frame: CGRect(x: (id - 1) * 1920, y: 0, width: 1920, height: 1080), scale: 1,
            refreshRate: 60)
    }

    func testEachGroupHasOneLeaderThatOpensBeforeTheDisplaysFollowingIt() async throws {
        for pass in Self.passes {
            let log = Log()
            log.lendsPlayer = pass.lendsPlayer
            let (host, spanStore) = try makeHost(log: log, span: pass.spanBefore)
            defer { host.shutdown() }
            await host.apply(pass.before.map { $0.bridged })
            spanStore.setEnabled(pass.span)
            let (made, stopped, reads) = (log.made.count, log.stopped, log.reads.count)
            await host.apply(pass.offers.map { $0.bridged })
            let outcome = Outcome(
                leaders: host.spanFollowerLeadersForTest, made: Array(log.made.dropFirst(made)),
                stopped: log.stopped.filter { !stopped.contains($0) }, spanning: log.spanning,
                reads: Array(log.reads.dropFirst(reads)))
            XCTAssertEqual(outcome, pass.outcome, pass.name)
        }
    }

    func testAFollowerIsReadyWithItsLeaderWhileItsGroupIsPausedOrHidden() async throws {
        for row in Self.readiness {
            let log = Log()
            (log.leaderReady, log.followerReady) = (row.leaderReady, row.followerReady)
            let (host, _) = try makeHost(log: log, span: true)
            defer { host.shutdown() }
            row.hidden.hide(on: host)
            await host.apply([1, 2].map { Offer($0, paused: row.paused.contains($0)).bridged })
            let attached = host.hostStatesForTest[2]?.phase
            log.surface(on: 1)?.markReady()
            XCTAssertEqual(
                [attached, host.hostStatesForTest[2]?.phase], [row.attached, row.afterLeader],
                "leader ready \(row.leaderReady), follower ready \(row.followerReady), "
                    + "paused \(row.paused.sorted()), hidden \(row.hidden)")
        }
    }

    func testAFailedLeaderFailsItsFollowersAndAFailedFollowerOnlyItself() async throws {
        for row in Self.failures {
            let log = Log()
            let (host, _) = try makeHost(log: log, span: true)
            defer { host.shutdown() }
            await host.apply([1, 2, 3].map { Offer($0).bridged })
            log.surface(on: row.failing)?.onPreparationFailure?(0, "the decoder stopped", true)
            XCTAssertEqual(host.hostStatesForTest.mapValues(\.phase), row.phases, "display \(row.failing) failed")
            XCTAssertEqual(host.spanFollowerLeadersForTest, row.leaders, "display \(row.failing) failed")
            XCTAssertEqual(log.stopped, row.stopped, "display \(row.failing) failed")
        }
    }

    /// A host over the four displays, with span on or off, whose files and surfaces `log` records.
    private func makeHost(log: Log, span: Bool) throws -> (NativeVideoWallpaperHost, DisplaySpanStore) {
        let (defaults, _) = try TemporaryDefaults.make(for: self)
        let spanStore = DisplaySpanStore(defaults: defaults)
        spanStore.setEnabled(span)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("span-derived-videos-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let displays = Self.displays
        var windows = 0
        let host = NativeVideoWallpaperHost(
            fetch: { [] },
            screens: { displays.map { ($0.id, $0.frame) } },
            refusal: { url in
                log.reads.append(url.lastPathComponent)
                return nil
            },
            makeSurface: { _, frame, key, _ in
                windows += 1
                let surface = FakeSpanVideoSurface(
                    displayID: key.displayID, frame: frame, windowNumber: windows, initiallyReady: log.leaderReady)
                log.record("open \(key.displayID)", surface)
                return surface
            },
            frameCenter: NotificationCenter(),
            workspaceCenter: NotificationCenter(),
            counters: RuntimeCounters(),
            storage: { _ in .internalVolume },
            derivedVideos: DerivedVideoCache(folder: { folder }),
            trimStore: VideoTrimStore(defaults: defaults),
            spanStore: spanStore,
            displayConfiguration: { DisplayConfiguration(displays: displays) },
            makeSpanFollower: { displayID, frame, leader in
                guard let leader = leader as? FakeSpanVideoSurface else { return nil }
                let spanned = (leader.spanDisplays ?? []).map { String($0.id) }.joined(separator: ",")
                let name = "follow \(displayID)←\(leader.displayID) over \(spanned)"
                guard log.lendsPlayer else {
                    log.record(name, nil)
                    return nil
                }
                windows += 1
                let follower = FakeSpanVideoSurface(
                    displayID: displayID, frame: frame, windowNumber: windows, isFollower: true,
                    leaderDisplayID: leader.displayID, initiallyReady: log.followerReady)
                log.record(name, follower)
                return follower
            })
        return (host, spanStore)
    }
}
