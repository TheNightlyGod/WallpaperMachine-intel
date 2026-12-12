/// Which display leads each group of displays that play one clip across a span, so that the group
/// plays a single player. A group is the displays offered one wallpaper under one admission key. It
/// is led by the display it is heard from, when exactly one of its displays is; else by the first of
/// its displays, in display order, that already plays the clip on its own and follows no one; else
/// by its lowest display. Every other display of the group follows the leader, and a display alone
/// in its group is not planned.
struct NativeVideoSpanPlan {
    /// The wallpaper and admission key a group's displays are offered.
    struct GroupKey: Hashable {
        let wallpaperID: String
        let admissionKey: UInt64
    }

    /// What the host knows of the displays it is about to open.
    struct Facts {
        /// The group of each wanted display.
        let wanted: [UInt32: GroupKey]
        /// The display each wanted display's offer is heard from.
        let audioSources: [UInt32: UInt32]
        /// Span is on.
        let enabled: Bool
    }

    /// Each display of a group of two or more, mapped to its group's leader; a leader maps to itself.
    let leaderByDisplay: [UInt32: UInt32]

    /// The plan for `facts`. `isLiveLeader` answers whether a display already plays its group's clip
    /// on a surface of its own and follows no one. It is asked only about a group no single display's
    /// sound decides: about its displays in display order until one answers yes, and about the groups
    /// in the order of their lowest displays.
    static func classify(_ facts: Facts, isLiveLeader: (UInt32, GroupKey) -> Bool) -> NativeVideoSpanPlan {
        guard facts.enabled else { return NativeVideoSpanPlan(leaderByDisplay: [:]) }
        var leaderByDisplay: [UInt32: UInt32] = [:]
        for (key, members) in groups(of: facts.wanted).sorted(by: { $0.value[0] < $1.value[0] })
        where members.count >= 2 {
            let memberSet = Set(members)
            let audioSources = Set(members.compactMap { facts.audioSources[$0] }.filter { memberSet.contains($0) })
            let leader: UInt32
            if audioSources.count == 1, let source = audioSources.first {
                leader = source
            } else {
                leader = members.first { isLiveLeader($0, key) } ?? members[0]
            }
            for id in members { leaderByDisplay[id] = leader }
        }
        return NativeVideoSpanPlan(leaderByDisplay: leaderByDisplay)
    }

    /// The displays of each group, in display order.
    static func groups(of displays: [UInt32: GroupKey]) -> [GroupKey: [UInt32]] {
        Dictionary(grouping: displays) { $0.value }.mapValues { $0.map { $0.key }.sorted() }
    }

    func isFollower(_ displayID: UInt32) -> Bool {
        guard let leader = leaderByDisplay[displayID] else { return false }
        return leader != displayID
    }

    func members(ofLeader leaderID: UInt32) -> [UInt32] {
        leaderByDisplay.compactMap { $0.value == leaderID ? $0.key : nil }.sorted()
    }

    /// `wanted` in the order its displays open: every display that follows no one, then the
    /// followers, each in display order, so that a follower's leader is open when it attaches.
    func openingOrder<Offer>(of wanted: [UInt32: Offer]) -> [(key: UInt32, value: Offer)] {
        wanted.sorted { lhs, rhs in
            let lhsFollower = isFollower(lhs.key) ? 1 : 0
            let rhsFollower = isFollower(rhs.key) ? 1 : 0
            return lhsFollower != rhsFollower ? lhsFollower < rhsFollower : lhs.key < rhs.key
        }
    }
}
