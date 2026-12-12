import Foundation

/// A folder of the user's own wallpapers that the library follows: files added to it are imported,
/// and with `mirrorsDeletions` files deleted from it leave the library (docs/features/linked-folders.md).
///
/// Local to this Mac: never part of a backup or a sync folder snapshot, since paths and bookmarks
/// differ between Macs.
struct LinkedFolder: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var path: String
    /// A plain bookmark, not a security-scoped one: the app is not sandboxed. It finds the folder
    /// again after it is renamed or moved on its disk.
    var bookmark: Data?
    var sourceRoot: LinkedFolderSourceIdentity?
    /// Off by default: a file deleted from the folder leaves its wallpaper in the library.
    var mirrorsDeletions: Bool
    var record: LinkedFolderRecord
    var destinations: [String: LinkedFolderDestinationIdentity]?

    init(id: UUID = UUID(), path: String, bookmark: Data? = nil, sourceRoot: LinkedFolderSourceIdentity? = nil, mirrorsDeletions: Bool = false,
         record: LinkedFolderRecord = LinkedFolderRecord()) {
        self.id = id
        self.path = path
        self.bookmark = bookmark
        self.sourceRoot = sourceRoot
        self.mirrorsDeletions = mirrorsDeletions
        self.record = record
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
}

/// What one link knows about its folder: which library item each file became, and what it saw of
/// the files it has not imported yet.
struct LinkedFolderRecord: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable {
            case present
            /// The file left the folder while Mirror deletions was off, or the user chose to keep
            /// its wallpaper: the wallpaper stays and is never removed for it later.
            case missing
            /// The file left, but removing its wallpaper is waiting for the user's decision.
            case held
            /// The file left the folder with Mirror deletions on: its wallpaper is due to be
            /// removed. The entry is kept until it is, so a file that comes back (under its name or,
            /// renamed, under its file id) is recognised and its removal called off.
            case leaving
        }

        /// The file's name inside the folder.
        var path: String
        var libraryID: String
        var stamp: LinkedFolderStamp
        /// True when this link put the item in the library. An item that was already there (a
        /// Workshop item, a hand import of the same name, another link's) is never replaced or
        /// removed for this folder.
        var owned: Bool
        var state: State = .present
        /// True when the user confirmed this `leaving` removal; one decided automatically still
        /// counts toward the share of removals that waits to be asked about.
        var removalConfirmed: Bool?
    }

    var entries: [Entry] = []
    /// What the last check saw of files waiting to be imported. One is imported once two checks
    /// in a row see the same size and modification date, so a file still being copied is not.
    var pending: [String: LinkedFolderStamp] = [:]
    /// Files whose last import failed: retried on change, relaunch or library-drive recovery.
    var failed: [String: LinkedFolderStamp] = [:]
    /// Library items due to be removed that no file stands for any more: the item a renamed and
    /// changed file was imported anew from.
    var pendingRemovals: [String] = []
    /// Replaced items held for the user's go-ahead along with any held departures.
    var heldRemovals: [String] = []
    /// The pending replacements the user already approved; absent in older records.
    var confirmedReplacements: Set<String>?
    var importedNames: [String: String]?
    struct PlaceholderEvidence: Codable, Equatable, Sendable {
        var versions: [String: LinkedFolderPlaceholderVersion]
        var unresolved: Set<LinkedFolderSourceIdentity>
    }
    var placeholderEvidence: PlaceholderEvidence?
}

/// A file's identity and content metadata, compared between scans before an import.
struct LinkedFolderStamp: Codable, Equatable, Sendable {
    var size: Int64
    /// Milliseconds since 1970, so a stamp read back from disk compares equal to a fresh one.
    var modified: Int64
    /// For a project folder, a digest of each file's relative path, size, date and file id, so
    /// two files that swap names change the stamp although the totals do not.
    var fingerprint: String?
    var source: LinkedFolderSourceIdentity?
    struct PresetBase: Codable, Equatable, Sendable {
        struct Sibling: Codable, Equatable, Sendable {
            let source: LinkedFolderSourceIdentity
            let fingerprint: String
        }
        let name: String
        let sibling: Sibling?
    }
    var presetBase: PresetBase?

    init(size: Int64, modified: Int64, fingerprint: String? = nil) {
        self.size = size
        self.modified = modified
        self.fingerprint = fingerprint
    }

    init(size: Int64, modified date: Date, fingerprint: String? = nil) {
        self.init(size: size, modified: Self.milliseconds(date), fingerprint: fingerprint)
    }

    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}

/// What a look at a linked folder found.
enum LinkedFolderScan: Equatable, Sendable {
    /// The folder is missing, unreadable, in the Trash or on a disk that is not connected:
    /// nothing may be concluded from it, and nothing is removed.
    case unavailable
    case changedDuringScan
    case contents(Contents)

    struct Contents: Equatable, Sendable {
        /// Where the folder is now, which a bookmark may have followed to a new name.
        var folder: URL
        var items: [Item]
        /// Every name in the folder, whether or not it could be read: the items, files iCloud Drive
        /// evicted to a `.name.icloud` placeholder, a project folder whose contents cannot be read.
        /// A recorded file whose name is here is never taken for deleted.
        var present: Set<String>
        var unreadableOriginalNames: Set<String> = []
        var directoryVersion: LinkedFolderDirectoryVersion?
        var sourceRoot: LinkedFolderSourceIdentity?
        var identities: [String: LinkedFolderSourceIdentity]
        var excludedSources: Set<LinkedFolderSourceIdentity> = []
        var placeholders: [String: LinkedFolderPlaceholderVersion] = [:]
        var hasUnverifiableSources = false
        var hasUnidentifiedSources: Bool { hasUnverifiableSources || !placeholders.isEmpty }

        func eligibleReplacements(in record: LinkedFolderRecord, includingHeld: Bool = false) -> Set<String> {
            let candidates = includingHeld ? record.pendingRemovals + record.heldRemovals : record.pendingRemovals
            guard !candidates.isEmpty, !hasUnidentifiedSources else { return [] }
            let readable = Set(items.map(\.path))
            let liveIDs = Set(items.map { $0.libraryID.lowercased() })
            let unclassified = present.subtracting(readable).union(unreadableOriginalNames)
            let unknownLegacySource = !identities.keys.allSatisfy(readable.contains)
            return Set(candidates.filter { id in
                guard !liveIDs.contains(id.lowercased()) else { return false }
                guard let name = record.importedNames?[id] else { return !unknownLegacySource }
                return !unclassified.contains(name)
            })
        }

        init(folder: URL, items: [Item], alsoPresent: Set<String> = [], identities: [String: LinkedFolderSourceIdentity]? = nil) {
            self.folder = folder
            self.items = items
            self.present = Set(items.map(\.path)).union(alsoPresent)
            self.identities = identities ?? Dictionary(uniqueKeysWithValues: items.compactMap { item in
                item.stamp.source.map { (item.path, $0) }
            })
        }
    }

    /// A file the library can import, or a Wallpaper Engine project folder.
    struct Item: Equatable, Sendable {
        var path: String
        /// The library id an import gives it (`WallpaperImportService.libraryID(forSourceNamed:isDirectory:)`).
        var libraryID: String
        var stamp: LinkedFolderStamp
    }
}
