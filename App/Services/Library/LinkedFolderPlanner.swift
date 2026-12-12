import Foundation

/// Works out what one look at a linked folder changes in the library, from the folder as it is now
/// and what the link recorded. Pure: no disk, no clock and no library, so every rule is testable.
enum LinkedFolderPlanner {
    struct Plan: Equatable, Sendable {
        /// Files to import now: new or changed, and the same size and date as at the last check.
        var imports: [LinkedFolderScan.Item] = []
        /// Library items to remove now: wallpapers of files that left (`leaving`) and items no file
        /// stands for any more. The coordinator asks again just before removing.
        var removals: [String] = []
        /// Library items whose files left the folder in a number too large to remove without asking.
        var held: [String] = []
        /// The record after this look, before any import or removal ran.
        var record: LinkedFolderRecord
        /// A file is settling or waiting for a competing import's outcome: look again shortly.
        var needsRecheck = false
        var isUnavailable = false
    }

    /// More removals than this at once are held for confirmation.
    static let massRemovalCount = 20
    /// Removing more than this share of the link's wallpapers at once is held for confirmation.
    static let massRemovalShare = 0.25

    static func plan(
        record: LinkedFolderRecord, scan: LinkedFolderScan, mirrorsDeletions: Bool, installed: Set<String>
    ) -> Plan {
        guard case .contents(let contents) = scan else {
            // A folder that cannot be read says nothing about its files: wait for it.
            return Plan(record: record, isUnavailable: true)
        }
        var plan = Plan(record: record)
        var next = record
        let items = Dictionary(contents.items.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var pathsBySource = Dictionary(grouping: contents.identities, by: \.value)
            .mapValues { $0.map(\.key).sorted(by: >) }
        let observedSources = Set(contents.identities.values).union(contents.excludedSources)
        let linkIDs = Dictionary(grouping: observedSources, by: \.volume).mapValues { Set($0.map(\.linkID)) }
        // The library may be on a volume that ignores case, where `Rain.mp4` lands on `rain.mp4`.
        let installedKeys = Set(installed.map { $0.lowercased() })

        var kept: [LinkedFolderRecord.Entry] = []
        var unmatched: [LinkedFolderRecord.Entry] = []
        var known = Set<String>()
        // A leaving item that is no longer installed has been removed: its entry is done.
        for entry in record.entries where !((entry.state == .leaving || entry.state == .held) && !installed.contains(entry.libraryID)) {
            if let source = entry.stamp.source, contents.identities[entry.path] == source,
               known.insert(entry.path).inserted {
                kept.append(entry)
            } else {
                unmatched.append(entry)
            }
        }

        // A file that left under one name and is here under another is the same file renamed.
        var unmatchedByIdentity: [LinkedFolderRecord.Entry] = []
        matchRenames: for var entry in unmatched {
            if let source = entry.stamp.source {
                while let path = pathsBySource[source]?.popLast() {
                    guard known.insert(path).inserted else { continue }
                    entry.path = path
                    kept.append(entry)
                    continue matchRenames
                }
            }
            unmatchedByIdentity.append(entry)
        }

        var ambiguous = Set<LinkedFolderSourceIdentity>()
        next.placeholderEvidence = nil
        if contents.hasUnidentifiedSources {
            ambiguous = Set(unmatchedByIdentity.compactMap(\.stamp.source)).subtracting(observedSources)
            if !contents.hasUnverifiableSources {
                if let prior = record.placeholderEvidence,
                   contents.placeholders.allSatisfy({ prior.versions[$0.key] == $0.value }) {
                    ambiguous.formIntersection(prior.unresolved)
                }
                next.placeholderEvidence = .init(versions: contents.placeholders, unresolved: ambiguous)
            }
        }

        var entries: [LinkedFolderRecord.Entry] = []
        var departed: [LinkedFolderRecord.Entry] = []
        for var entry in unmatchedByIdentity {
            // Another tracked source moved onto this path. Keep the displaced wallpaper in the
            // library, but release its claim: two entries must never own the same source name.
            guard !known.contains(entry.path) else { continue }
            if contents.present.contains(entry.path) {
                known.insert(entry.path)
                if contents.hasUnidentifiedSources, items[entry.path] != nil,
                   entry.stamp.source.map(ambiguous.contains) ?? true {
                    entries.append(entry)
                } else {
                    kept.append(entry)
                }
            } else if let source = entry.stamp.source, contents.excludedSources.contains(source) {
                kept.append(entry)
            } else if contents.hasUnidentifiedSources {
                entries.append(entry)
            } else if let source = entry.stamp.source, linkIDs[source.volume]?.contains(source.linkID) != true {
                departed.append(entry)
            } else if entry.owned {
                // No durable identity, or the ID survives with a different birth time: the
                // file may have been renamed and re-dated. Do not trash its wallpaper.
                entry.state = .missing
                entries.append(entry)
            }
        }
        var claimed = Set(kept.map { $0.libraryID.lowercased() })
        var reserved = Set<String>()
        for var entry in kept {
            guard let item = items[entry.path] else {
                // Here but unreadable, or evicted by iCloud Drive: still the folder's, never removed.
                if entry.state == .leaving || entry.state == .held {
                    entry.state = .present
                    entry.removalConfirmed = nil
                }
                entries.append(entry)
                continue
            }
            // Back in the folder: a removal still due is called off.
            entry.state = .present
            entry.removalConfirmed = nil
            if entry.stamp.source != item.stamp.source {
                entry.stamp = unsettled(item)
            }
            let key = item.libraryID.lowercased()
            let sameTarget = key == entry.libraryID.lowercased()
            if item.stamp == entry.stamp {
                next.pending[item.path] = nil
                next.failed[item.path] = nil
            } else if !entry.owned {
                // Never copied over an item this link did not import.
                entry.stamp = item.stamp
            } else if (!sameTarget && (installedKeys.contains(key) || claimed.contains(key)))
                        || (sameTarget && !installed.contains(entry.libraryID) && installed.contains(item.libraryID)) {
                // Renamed and changed onto an id another wallpaper has (on a case-sensitive volume,
                // also one that differs only in case): never imported over it.
                next.pending[item.path] = nil
            } else if reserved.contains(key) {
                plan.needsRecheck = true
            } else if settled(item, in: &next, plan: &plan) {
                var target = item
                if sameTarget {
                    target.libraryID = entry.libraryID
                }
                plan.imports.append(target)
                reserved.insert(key)
            }
            entries.append(entry)
        }

        for item in contents.items where !known.contains(item.path) {
            let key = item.libraryID.lowercased()
            if reserved.contains(key) {
                plan.needsRecheck = true
                continue
            }
            // A wallpaper of the same id only in case that is installed separately (a case-sensitive
            // volume) is somebody else's: the returning file never reclaims through it.
            let reclaimable = { (id: String) in id == item.libraryID || !installed.contains(item.libraryID) }
            if let index = next.pendingRemovals.firstIndex(where: { $0.lowercased() == key }),
               installed.contains(next.pendingRemovals[index]), reclaimable(next.pendingRemovals[index]) {
                // Back before its wallpaper was removed: it stays, and is imported over it once
                // settled, since its contents may differ from what the library holds.
                let id = next.pendingRemovals.remove(at: index)
                entries.append(.init(path: item.path, libraryID: id, stamp: unsettled(item), owned: true))
                claimed.insert(key)
                plan.needsRecheck = true
            } else if let index = next.heldRemovals.firstIndex(where: { $0.lowercased() == key }),
                      installed.contains(next.heldRemovals[index]), reclaimable(next.heldRemovals[index]) {
                // Back while its removal was held: it stays, is no longer asked about, and is
                // imported over it once settled.
                let id = next.heldRemovals.remove(at: index)
                entries.append(.init(path: item.path, libraryID: id, stamp: unsettled(item), owned: true))
                claimed.insert(key)
                plan.needsRecheck = true
            } else if installedKeys.contains(key) || claimed.contains(key) {
                // Somebody else's item of the same id: recorded, never replaced or removed.
                entries.append(.init(path: item.path, libraryID: item.libraryID, stamp: item.stamp, owned: false))
                claimed.insert(key)
                next.pending[item.path] = nil
            } else if settled(item, in: &next, plan: &plan) {
                // Reserved, so a second new file of the same id in this look is not imported over it.
                plan.imports.append(item)
                reserved.insert(key)
            }
        }

        for var entry in departed where entry.owned {
            if !mirrorsDeletions {
                entry.state = .missing
            } else if entry.state == .present {
                entry.state = .leaving
                entry.removalConfirmed = nil
            }
            entries.append(entry)
        }

        let present = Set(contents.items.map(\.path))
        next.pending = next.pending.filter { present.contains($0.key) }
        next.failed = next.failed.filter { present.contains($0.key) }
        let referenced = Set(entries.filter { $0.state != .leaving }.map(\.libraryID))
        var seen = Set<String>()
        next.pendingRemovals = mirrorsDeletions ? next.pendingRemovals.filter {
            installed.contains($0) && !referenced.contains($0) && seen.insert($0).inserted
        } : []
        next.heldRemovals = mirrorsDeletions ? next.heldRemovals.filter {
            installed.contains($0) && !referenced.contains($0) && seen.insert($0).inserted
        } : []
        next.entries = entries.sorted { $0.path < $1.path }
        if let names = next.importedNames {
            let owned = Set(entries.filter(\.owned).map(\.libraryID)).union(next.pendingRemovals).union(next.heldRemovals)
            next.importedNames = names.filter { owned.contains($0.key) }
        }
        plan.held = holdMassRemovals(in: &next, scan: contents, beforeScan: record.entries)
        plan.removals = contents.hasUnidentifiedSources ? [] : dueRemovals(next, installed: installed, scan: contents)
        plan.record = next
        return plan
    }

    /// The library items `record` has decided to remove and that are still installed: the
    /// wallpapers of files that left, and items no file stands for any more.
    /// Only exact ids: a wallpaper that matches only by case may be somebody else's on a
    /// case-sensitive volume. `recordImport` keeps the library's spelling, so the link's own ids
    /// match exactly.
    static func dueRemovals(_ record: LinkedFolderRecord, installed: Set<String>, scan: LinkedFolderScan.Contents? = nil) -> [String] {
        let keep = Set(record.entries.filter { $0.state != .leaving }.map { $0.libraryID.lowercased() })
        let eligible = scan?.eligibleReplacements(in: record)
        let replacements = record.pendingRemovals.filter { eligible?.contains($0) != false }
        var seen = Set<String>()
        return (record.entries.filter { $0.state == .leaving && $0.owned }.map(\.libraryID) + replacements)
            .filter { installed.contains($0) && !keep.contains($0.lowercased()) && seen.insert($0).inserted }
    }

    /// Follow this source, but do not mistake its current content for what was last imported.
    private static func unsettled(_ item: LinkedFolderScan.Item) -> LinkedFolderStamp {
        var stamp = LinkedFolderStamp(size: -1, modified: 0)
        stamp.source = item.stamp.source
        return stamp
    }

    /// Whether removing `count` of a link's `total` wallpapers at once needs the user's go-ahead.
    /// A single removal never does, however small the folder.
    static func isMassRemoval(_ count: Int, of total: Int) -> Bool {
        count > 1 && (count > massRemovalCount || Double(count) > Double(total) * massRemovalShare)
    }

    /// Records what an import of `item` did. `importedID` is the id it has in the library now, or
    /// nil when it failed. Ownership requires a receipt from the importer for the copy on disk.
    /// A renamed file that was changed comes back
    /// under its new name's id; the item under the old one is then due for removal when Mirror
    /// deletions is on.
    static func recordImport(
        _ item: LinkedFolderScan.Item, importedID: String?, owned: Bool, mirrorsDeletions: Bool,
        in record: inout LinkedFolderRecord
    ) {
        record.pending[item.path] = nil
        guard let id = importedID else {
            record.failed[item.path] = item.stamp
            return
        }
        record.failed[item.path] = nil
        let index = record.entries.firstIndex(where: { $0.path == item.path })
        let previous = index.map { record.entries[$0] }
        let entry = LinkedFolderRecord.Entry(path: item.path, libraryID: id, stamp: item.stamp, owned: owned)
        if let index, let previous {
            record.entries[index] = entry
            // Compared without case: on the usual case-insensitive library volume a rename that
            // only changes case lands in the same folder, which must not then be removed.
            let old = previous.libraryID.lowercased()
            if owned, previous.owned, old != id.lowercased(), mirrorsDeletions,
               !record.entries.contains(where: { $0.libraryID.lowercased() == old }) {
                record.pendingRemovals.append(previous.libraryID)
            }
        } else {
            record.entries.append(entry)
            record.entries.sort { $0.path < $1.path }
        }
        if owned {
            record.pendingRemovals.removeAll { $0 == id }
            if record.importedNames == nil { record.importedNames = [:] }
            record.importedNames?[id] = item.path
        }
    }

    /// What an import report says became of `item`: the id it has in the library (identical
    /// content already there counts), a failure, or not reached by a cancelled import.
    static func outcome(of item: LinkedFolderScan.Item, in report: WallpaperImportService.Report) -> Outcome {
        if report.changedSources.contains(item.path) { return .notReached }
        if report.failedSources.contains(item.path) { return .failed }
        let id = report.recognizedWorkshopIDs[item.path] ?? item.libraryID
        if let imported = report.importedIDs.first(where: { $0 == id }) { return .imported(imported) }
        if report.skipped.contains(item.path) { return .imported(id) }
        return report.cancelled ? .notReached : .failed
    }

    enum Outcome: Equatable, Sendable {
        case imported(String)
        case failed
        case notReached
    }

    /// After a scan or import, weighs unconfirmed departures and eligible replacements together.
    /// An ineligible replacement keeps its queued or held state until the scan clears it.
    static func holdMassRemovals(
        in record: inout LinkedFolderRecord, scan: LinkedFolderScan.Contents, beforeScan: [LinkedFolderRecord.Entry]? = nil
    ) -> [String] {
        let confirmed = record.confirmedReplacements?.intersection(record.pendingRemovals) ?? []
        record.confirmedReplacements = confirmed.isEmpty ? nil : confirmed
        guard !scan.hasUnidentifiedSources else { return [] }
        let eligible = scan.eligibleReplacements(in: record, includingHeld: true).subtracting(confirmed)
        let replacements = record.pendingRemovals.filter(eligible.contains)
        let heldReplacements = record.heldRemovals.filter(eligible.contains)
        let departures = record.entries.indices.filter {
            let entry = record.entries[$0]
            return entry.owned && (entry.state == .held || (entry.state == .leaving && entry.removalConfirmed != true))
        }
        let total = (beforeScan ?? record.entries).lazy.filter {
            $0.owned && $0.state != .missing && !($0.state == .leaving && $0.removalConfirmed == true)
        }.count
        let alreadyHeld = !heldReplacements.isEmpty || departures.contains { record.entries[$0].state == .held }
        guard alreadyHeld || isMassRemoval(departures.count + replacements.count, of: total) else { return [] }
        for index in departures { record.entries[index].state = .held }
        record.pendingRemovals.removeAll(where: eligible.contains)
        record.heldRemovals += replacements
        return departures.map { record.entries[$0].libraryID } + heldReplacements + replacements
    }

    /// The user confirmed held removals: those files' wallpapers are due to be removed.
    static func confirmHeld(_ ids: [String], in record: inout LinkedFolderRecord) {
        let confirmed = Set(ids)
        let replaced = record.heldRemovals.filter { confirmed.contains($0) }
        record.heldRemovals.removeAll { confirmed.contains($0) }
        record.pendingRemovals += replaced.filter { !record.pendingRemovals.contains($0) }
        if !replaced.isEmpty {
            record.confirmedReplacements = (record.confirmedReplacements ?? []).union(replaced)
        }
        for index in record.entries.indices
        where confirmed.contains(record.entries[index].libraryID) && record.entries[index].owned
            && record.entries[index].state == .held {
            record.entries[index].state = .leaving
            record.entries[index].removalConfirmed = true
        }
    }

    /// The user kept held items: they stay in the library and are never removed for this folder.
    static func keepHeld(_ ids: [String], in record: inout LinkedFolderRecord) {
        let keep = Set(ids)
        record.heldRemovals.removeAll { keep.contains($0) }
        for index in record.entries.indices
        where keep.contains(record.entries[index].libraryID) && record.entries[index].state == .held {
            record.entries[index].state = .missing
        }
    }

    /// Mirror deletions went off: nothing still due is removed; those wallpapers are kept.
    static func stopMirroring(_ record: inout LinkedFolderRecord) {
        for index in record.entries.indices where record.entries[index].state == .leaving || record.entries[index].state == .held {
            record.entries[index].state = .missing
        }
        record.pendingRemovals = []
        record.heldRemovals = []
        record.confirmedReplacements = nil
    }

    /// `ids` left the library: their leaving entries and queued removals are done.
    static func recordRemoved(_ ids: Set<String>, in record: inout LinkedFolderRecord) {
        record.entries.removeAll { $0.state == .leaving && ids.contains($0.libraryID) }
        record.pendingRemovals.removeAll { ids.contains($0) }
        record.confirmedReplacements?.subtract(ids)
    }

    /// True when `item` looks the same as at the last check, so it is not being written any more.
    /// Otherwise remembers how it looks now and asks for another check. A file whose import
    /// failed is not tried again until it changes.
    private static func settled(_ item: LinkedFolderScan.Item, in record: inout LinkedFolderRecord, plan: inout Plan) -> Bool {
        if record.failed[item.path] == item.stamp { return false }
        record.failed[item.path] = nil
        if record.pending[item.path] == item.stamp { return true }
        record.pending[item.path] = item.stamp
        plan.needsRecheck = true
        return false
    }
}
