import Foundation
import Observation

/// Recorded usage for one wallpaper: how many times it was activated and how long it has been
/// active on screen.
struct WallpaperUsageStats: Codable, Equatable, Sendable {
    /// Number of times this wallpaper entered active playback on a display.
    var useCount: Int
    /// Total active duration across displays in seconds (wall-clock time active on at least one display).
    var totalSeconds: TimeInterval

    var hasUsage: Bool { useCount > 0 || totalSeconds > 0 }

    init(useCount: Int = 0, totalSeconds: TimeInterval = 0) {
        self.useCount = max(0, useCount)
        self.totalSeconds = totalSeconds.isFinite ? max(0, totalSeconds) : 0
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let count = (try? container.decodeIfPresent(Int.self, forKey: .useCount)) ?? 0
        let seconds = (try? container.decodeIfPresent(TimeInterval.self, forKey: .totalSeconds)) ?? 0
        self.init(useCount: count, totalSeconds: seconds)
    }
}

/// Per-wallpaper activation counts and active durations, kept in one small JSON file.
///
/// Duration is measured on a monotonic awake clock (`ProcessInfo.processInfo.systemUptime`) without
/// background polling timers: elapsed time is folded into stored totals when wallpapers switch,
/// playback pauses, displays sleep, the session locks, the control panel opens or the app quits.
/// Showing the same wallpaper on multiple displays simultaneously counts wall-clock time once.
@MainActor
@Observable
final class WallpaperUsageStore {
    static let saveInterval: TimeInterval = 300

    @ObservationIgnored private let file: URL?
    @ObservationIgnored private let now: @MainActor () -> TimeInterval
    private(set) var entries: [String: WallpaperUsageStats]
    /// Moves whenever stored usage or active tracking membership changes, so sorts and views refresh.
    private(set) var revision: UInt64 = 0

    @ObservationIgnored private var activeSince: [String: TimeInterval] = [:]
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var lastSaveUptime: TimeInterval?

    /// A nil file keeps usage in memory, including in unit-test hosts.
    init(file: URL? = nil, now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.file = file
        self.now = now
        if let file, FileManager.default.fileExists(atPath: file.path) {
            do {
                let decoded = try JSONDecoder().decode([String: WallpaperUsageStats].self, from: Data(contentsOf: file))
                entries = decoded.filter { !$0.key.isEmpty && $0.value.hasUsage }
            } catch {
                AppLog.error("Wallpaper usage stats could not be read and start empty: \(error.localizedDescription)")
                entries = [:]
            }
        } else {
            entries = [:]
        }
    }

    /// Usage stats for one wallpaper, including any currently running session.
    func stats(for id: String) -> WallpaperUsageStats {
        var result = entries[id] ?? WallpaperUsageStats()
        if let started = activeSince[id] {
            let elapsed = now() - started
            if elapsed.isFinite, elapsed > 0 {
                result.totalSeconds += elapsed
            }
        }
        return result
    }

    /// Usage stats for every recorded or currently active wallpaper, with live durations folded in.
    func allStats() -> [String: WallpaperUsageStats] {
        guard !activeSince.isEmpty else { return entries }
        let current = now()
        var result = entries
        for (id, started) in activeSince {
            var stat = result[id] ?? WallpaperUsageStats()
            let elapsed = current - started
            if elapsed.isFinite, elapsed > 0 {
                stat.totalSeconds += elapsed
            }
            if stat.hasUsage {
                result[id] = stat
            }
        }
        return result
    }

    /// Whether `id` is currently accumulating active duration.
    func isTracking(_ id: String) -> Bool {
        activeSince[id] != nil
    }

    /// Seeds `useCount = 1` once for wallpapers already active on launch that have no recorded uses
    /// yet. Never increments wallpapers that already have a count, so relaunches do not inflate uses.
    func seedInitialActive(_ activeIDs: Set<String>) {
        var changed = false
        for id in activeIDs where !id.isEmpty {
            var stat = entries[id] ?? WallpaperUsageStats()
            if stat.useCount == 0 {
                stat.useCount = 1
                entries[id] = stat
                changed = true
            }
        }
        guard changed else { return }
        revision &+= 1
        dirty = true
        save(at: now())
    }

    /// Records a new activation for each distinct wallpaper that just became active.
    func recordActivations(_ wallpaperIDs: Set<String>) {
        var changed = false
        for id in wallpaperIDs where !id.isEmpty {
            var stat = entries[id] ?? WallpaperUsageStats()
            stat.useCount += 1
            entries[id] = stat
            changed = true
        }
        guard changed else { return }
        revision &+= 1
        dirty = true
        save(at: now())
    }

    /// Synchronizes which wallpapers are accumulating duration right now.
    ///
    /// Leaving the active set, pausing playback, display sleep, screen lock or system sleep commits
    /// elapsed time for every stopped session and saves it immediately.
    func syncActive(_ activeIDs: Set<String>, tracking: Bool, flushIfStopped: Bool = false) {
        let current = now()
        let target: Set<String> = tracking ? activeIDs.filter { !$0.isEmpty } : []
        var membershipChanged = false
        var stoppedAny = false

        for id in Array(activeSince.keys) where !target.contains(id) {
            if let started = activeSince.removeValue(forKey: id) {
                stoppedAny = true
                membershipChanged = true
                commitInterval(for: id, from: started, to: current)
            }
        }
        for id in target where activeSince[id] == nil {
            activeSince[id] = current
            membershipChanged = true
        }

        if membershipChanged {
            revision &+= 1
        }
        if dirty && (stoppedAny || (flushIfStopped && !tracking)) {
            save(at: current)
        }
    }

    /// Commits in-progress duration into stored totals so sorting and views reflect current time,
    /// persisting to disk when `flushIfDue` is set and `saveInterval` has elapsed.
    func commitElapsed(flushIfDue: Bool = false) {
        let current = now()
        var committed = false
        for (id, started) in activeSince {
            if commitInterval(for: id, from: started, to: current) {
                activeSince[id] = current
                committed = true
            }
        }
        if committed {
            revision &+= 1
        }
        if flushIfDue, dirty {
            let due = lastSaveUptime.map { current - $0 >= Self.saveInterval } ?? true
            if due { save(at: current) }
        }
    }

    /// Drops usage records and active timers for deleted wallpapers.
    func forget(_ ids: Set<String>) {
        var removedEntry = false
        var removedActive = false
        for id in ids {
            if activeSince.removeValue(forKey: id) != nil { removedActive = true }
            if entries.removeValue(forKey: id) != nil { removedEntry = true }
        }
        guard removedEntry || removedActive else { return }
        revision &+= 1
        if removedEntry {
            dirty = true
            save(at: now())
        }
    }

    /// Stops all active tracking and persists any uncommitted duration before shutdown.
    func stop() {
        syncActive([], tracking: false, flushIfStopped: true)
        flush()
    }

    func flush() {
        if dirty { save(at: now()) }
    }

    @discardableResult
    private func commitInterval(for id: String, from started: TimeInterval, to current: TimeInterval) -> Bool {
        let elapsed = current - started
        guard elapsed.isFinite, elapsed > 0 else { return false }
        var stat = entries[id] ?? WallpaperUsageStats()
        stat.totalSeconds += elapsed
        entries[id] = stat
        dirty = true
        return true
    }

    private func save(at uptime: TimeInterval) {
        guard let file else {
            dirty = false
            lastSaveUptime = uptime
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            dirty = false
            lastSaveUptime = uptime
        } catch {
            AppLog.error("Wallpaper usage stats could not be saved: \(error.localizedDescription)")
        }
    }
}
