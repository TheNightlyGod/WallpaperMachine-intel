import XCTest

@testable import WallpaperMachine

/// Which display leads a group of a span, for every combination of the displays a pair is heard
/// from and of which of the two already plays the clip on its own, with span on and off and the
/// displays each row asked about; then groups beyond a pair, how displays are grouped, each
/// display's role and the order the displays open in.
final class NativeVideoSpanPlanTests: XCTestCase {
    private typealias GroupKey = NativeVideoSpanPlan.GroupKey

    /// A question the plan asked: whether `display` already plays `group`'s clip on its own.
    private struct Ask: Equatable {
        let display: UInt32
        let group: GroupKey

        init(_ display: UInt32, _ group: GroupKey) {
            self.display = display
            self.group = group
        }
    }

    /// Displays 1 and 2 offered wallpaper a: the display each is heard from (9 is outside the
    /// group) and the displays already playing it on their own, then the leader and the displays
    /// asked about.
    private static let pairs: [(heardFrom: (UInt32, UInt32), live: Set<UInt32>, leader: UInt32, asked: [UInt32])] = [
        ((1, 1), [], 1, []),
        ((1, 1), [1], 1, []),
        ((1, 1), [2], 1, []),
        ((1, 1), [1, 2], 1, []),
        ((1, 2), [], 1, [1, 2]),
        ((1, 2), [1], 1, [1]),
        ((1, 2), [2], 2, [1, 2]),
        ((1, 2), [1, 2], 1, [1]),
        ((1, 9), [], 1, []),
        ((1, 9), [1], 1, []),
        ((1, 9), [2], 1, []),
        ((1, 9), [1, 2], 1, []),
        ((2, 1), [], 1, [1, 2]),
        ((2, 1), [1], 1, [1]),
        ((2, 1), [2], 2, [1, 2]),
        ((2, 1), [1, 2], 1, [1]),
        ((2, 2), [], 2, []),
        ((2, 2), [1], 2, []),
        ((2, 2), [2], 2, []),
        ((2, 2), [1, 2], 2, []),
        ((2, 9), [], 2, []),
        ((2, 9), [1], 2, []),
        ((2, 9), [2], 2, []),
        ((2, 9), [1, 2], 2, []),
        ((9, 1), [], 1, []),
        ((9, 1), [1], 1, []),
        ((9, 1), [2], 1, []),
        ((9, 1), [1, 2], 1, []),
        ((9, 2), [], 2, []),
        ((9, 2), [1], 2, []),
        ((9, 2), [2], 2, []),
        ((9, 2), [1, 2], 2, []),
        ((9, 9), [], 1, [1, 2]),
        ((9, 9), [1], 1, [1]),
        ((9, 9), [2], 2, [1, 2]),
        ((9, 9), [1, 2], 1, [1]),
    ]

    /// Groups beyond a pair: the wanted displays' groups, the display each is heard from and the
    /// displays already playing their group's clip on their own, then the leaders and the asks.
    private static let groupings: [(name: String, wanted: [UInt32: GroupKey], heardFrom: [UInt32: UInt32],
                                    live: Set<UInt32>, leaders: [UInt32: UInt32], asked: [Ask])] = [
        ("a display alone in its group is not planned, nor asked about",
         [1: .a, 2: .b], [1: 9, 2: 9], [1, 2], [:], []),
        ("wallpaper a under another admission key is another group",
         [1: .a, 2: .aUnderAnotherKey], [1: 9, 2: 9], [1, 2], [:], []),
        ("another wallpaper under a's admission key is another group",
         [1: .a, 2: .bUnderKeyOfA], [1: 9, 2: 9], [1, 2], [:], []),
        ("a group of three is asked about in display order until one display answers yes",
         [3: .a, 1: .a, 2: .a], [1: 9, 2: 9, 3: 9], [3], [1: 3, 2: 3, 3: 3],
         [Ask(1, .a), Ask(2, .a), Ask(3, .a)]),
        ("a group of three heard from one of its displays is led by it",
         [1: .a, 2: .a, 3: .a], [1: 3, 2: 3, 3: 9], [1], [1: 3, 2: 3, 3: 3], []),
        ("a group heard from a display of another group is not decided by it",
         [1: .a, 2: .a, 3: .b, 4: .b], [1: 3, 2: 3, 3: 3, 4: 3], [2], [1: 2, 2: 2, 3: 3, 4: 3],
         [Ask(1, .a), Ask(2, .a)]),
        ("each group is decided on its own, in the order of its lowest display",
         [4: .b, 2: .a, 3: .b, 1: .a], [1: 9, 2: 9, 3: 9, 4: 9], [4], [1: 1, 2: 1, 3: 4, 4: 4],
         [Ask(1, .a), Ask(2, .a), Ask(3, .b), Ask(4, .b)]),
    ]

    private static let groupsOf: [(wanted: [UInt32: GroupKey], groups: [GroupKey: [UInt32]])] = [
        ([:], [:]),
        ([1: .a], [.a: [1]]),
        ([3: .a, 1: .a, 2: .b], [.a: [1, 3], .b: [2]]),
        ([1: .a, 2: .aUnderAnotherKey, 3: .bUnderKeyOfA], [.a: [1], .aUnderAnotherKey: [2], .bUnderKeyOfA: [3]]),
    ]

    /// Displays 1 and 3 follow display 2, display 6 follows display 4, and display 5 is in no group.
    private static let plan = NativeVideoSpanPlan(leaderByDisplay: [1: 2, 2: 2, 3: 2, 4: 4, 6: 4])

    private static let roles: [(display: UInt32, follows: Bool, members: [UInt32])] = [
        (1, true, []), (2, false, [1, 2, 3]), (3, true, []), (4, false, [4, 6]), (5, false, []), (6, true, []),
    ]

    /// Displays 1 to 6 wanted, under each plan's leaders, and the order they open in.
    private static let openings: [(leaders: [UInt32: UInt32], order: [UInt32])] = [
        ([:], [1, 2, 3, 4, 5, 6]),
        ([1: 2, 2: 2, 3: 2, 4: 4, 6: 4], [2, 4, 5, 1, 3, 6]),
        ([1: 1, 2: 1, 5: 6, 6: 6], [1, 3, 4, 6, 2, 5]),
    ]

    /// With span off no display of the pair follows, and nothing is asked.
    func testAPairIsLedByItsSoundElseByADisplayPlayingAloneElseByItsLowestDisplay() {
        for row in Self.pairs {
            for enabled in [true, false] {
                let facts = NativeVideoSpanPlan.Facts(
                    wanted: [1: .a, 2: .a], audioSources: [1: row.heardFrom.0, 2: row.heardFrom.1], enabled: enabled)
                let (plan, asked) = Self.classify(facts, live: row.live)
                let name = "span on \(enabled), heard from \(row.heardFrom), playing on their own \(row.live.sorted())"
                XCTAssertEqual(plan.leaderByDisplay, enabled ? [1: row.leader, 2: row.leader] : [:], name)
                XCTAssertEqual(asked, enabled ? row.asked.map { Ask($0, .a) } : [], "\(name): asked")
            }
        }
    }

    func testEachGroupIsDecidedOnItsOwnInTheOrderOfItsLowestDisplay() {
        for row in Self.groupings {
            let facts = NativeVideoSpanPlan.Facts(wanted: row.wanted, audioSources: row.heardFrom, enabled: true)
            let (plan, asked) = Self.classify(facts, live: row.live)
            XCTAssertEqual(plan.leaderByDisplay, row.leaders, row.name)
            XCTAssertEqual(asked, row.asked, "\(row.name): asked")
        }
    }

    func testDisplaysAreGroupedByWallpaperAndAdmissionKeyInDisplayOrder() {
        for row in Self.groupsOf {
            XCTAssertEqual(NativeVideoSpanPlan.groups(of: row.wanted), row.groups, "\(row.wanted)")
        }
    }

    func testAFollowerIsAMemberOfItsLeadersGroupAndLeadsNone() {
        for row in Self.roles {
            XCTAssertEqual(Self.plan.isFollower(row.display), row.follows, "display \(row.display) follows")
            XCTAssertEqual(Self.plan.members(ofLeader: row.display), row.members, "display \(row.display) leads")
        }
    }

    func testEveryDisplayThatFollowsNoOneOpensBeforeTheFollowersEachInDisplayOrder() {
        let wanted = Dictionary(uniqueKeysWithValues: (1...6).map { (UInt32($0), "offer \($0)") })
        for row in Self.openings {
            let order = NativeVideoSpanPlan(leaderByDisplay: row.leaders).openingOrder(of: wanted)
            XCTAssertEqual(order.map { $0.key }, row.order, "\(row.leaders)")
            XCTAssertEqual(order.map { $0.value }, row.order.map { "offer \($0)" }, "\(row.leaders): offers")
        }
    }

    /// The plan for `facts`, with the displays in `live` already playing their group's clip, and what it asked.
    private static func classify(_ facts: NativeVideoSpanPlan.Facts, live: Set<UInt32>)
        -> (plan: NativeVideoSpanPlan, asked: [Ask])
    {
        var asked: [Ask] = []
        let plan = NativeVideoSpanPlan.classify(facts) { display, group in
            asked.append(Ask(display, group))
            return live.contains(display)
        }
        return (plan, asked)
    }
}

private extension NativeVideoSpanPlan.GroupKey {
    static let a = NativeVideoSpanPlan.GroupKey(wallpaperID: "a", admissionKey: 1)
    static let b = NativeVideoSpanPlan.GroupKey(wallpaperID: "b", admissionKey: 2)
    /// Wallpaper a under another admission key.
    static let aUnderAnotherKey = NativeVideoSpanPlan.GroupKey(wallpaperID: "a", admissionKey: 3)
    /// Another wallpaper under a's admission key.
    static let bUnderKeyOfA = NativeVideoSpanPlan.GroupKey(wallpaperID: "b", admissionKey: 1)
}
