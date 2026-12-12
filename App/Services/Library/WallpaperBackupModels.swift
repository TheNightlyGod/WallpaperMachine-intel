import Foundation

struct WallpaperBackupFailure: LocalizedError, Equatable, Sendable {
    let message: String
    var errorDescription: String? { message }
}

enum WallpaperBackupConflictPolicy: String, Codable, Sendable {
    case keepExisting, replace
}

struct WallpaperBackupLimits: Sendable {
    private static let entryLimit = 100_000
    private static let pathByteLimit = 1_024
    private static let preferenceByteLimit = WallpaperPresetStore.maximumDocumentBytes + 16 * 1_024 * 1_024
    var maximumEntries = Self.entryLimit
    var maximumBytes: Int64 = 64 * 1_024 * 1_024 * 1_024
    var maximumFileBytes: Int64 = 32 * 1_024 * 1_024 * 1_024
    // Budget JSON path escaping, entry fields/digests, base64 preferences and the header.
    var maximumManifestBytes = Self.entryLimit * (6 * Self.pathByteLimit + 256)
        + ((Self.preferenceByteLimit + 2) / 3) * 4 + 16 * 1_024
    var maximumPreferenceBytes = Self.preferenceByteLimit
    var maximumMetadataBytes = 16 * 1_024 * 1_024
    var maximumPathBytes = Self.pathByteLimit
    var maximumDepth = 32
}

struct WallpaperBackupEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case file, directory }
    var path: String
    var kind: Kind
    var size: Int64
    var digest: String?
}

struct WallpaperBackupManifest: Codable, Sendable {
    static let version = 1
    var version = Self.version
    var createdAt: Date
    var sourceSupportRoot: String
    var sourceSupportAliases: [String]?
    var includesLibrary: Bool
    /// Each value is an independently encoded property list, preserving Data vs dictionaries.
    var preferences: [String: Data]
    var entries: [WallpaperBackupEntry]
    var referenceRoots: [String] {
        Array(Set([sourceSupportRoot] + (sourceSupportAliases ?? []))).sorted { $0.count > $1.count }
    }
}

struct WallpaperBackupPreview: Sendable {
    var name: String
    var createdAt: Date
    var wallpaperCount: Int
    var presetCount: Int
    var collectionCount: Int
    var includesLibrary: Bool
    var byteCount: Int64
    var conflicts: [String]
    var warnings: [String]
    /// Binds confirmation to the package the user actually reviewed.
    var manifestDigest: String
}

struct WallpaperBackupRestoreReport: Sendable {
    var restoredPaths: [String]
    var warnings: [String]
    var recoveredInterruptedRestore: Bool = false
}

struct WallpaperBackupPending: Codable, Sendable {
    var version = 1
    var policy: WallpaperBackupConflictPolicy
    var manifestDigest: String
}

struct WallpaperBackupJournal: Codable, Sendable {
    struct FileIdentity: Codable, Equatable, Sendable {
        var volume: String
        var file: UInt64
        var birthSeconds: Int64
        var birthNanoseconds: Int64
    }
    struct Unit: Codable, Sendable {
        var path: String
        var existed: Bool
        var originalIdentity: FileIdentity?
    }
    var version = 1
    var units: [Unit]
    var originalPreferences: [String: Data]
    var absentPreferences: [String]
    var preferencesCommitted = false
    var rollbackComplete: Bool?
    /// The folder holding the live `Library` units and their own `old/` and `ready/`, when the
    /// library is not in the support root (`StorageLocation`); nil for the support root.
    var libraryRoot: String?
    /// That folder's `StorageLocation` marker, so recovery never takes an empty mount point left
    /// by a disconnected drive for it.
    var libraryMarker: String?
}

/// The preferences of a backup, each one its own property list. Which keys a backup carries and
/// what their values have to be is the table in `WallpaperBackupPreferenceCatalog`.
struct WallpaperBackupPreferences: Sendable {
    /// Local transaction recovery may restore these, but backup packages may never supply them.
    static let localRecoveryKeys: Set<String> = [WallpaperAutomationStore.handledKey, WallpaperAutomationStore.focusRestoreKey, WallpaperSpaceMonitor.visitsKey]
    /// Every key the catalog has a row for.
    static let allowedKeys = WallpaperBackupPreferenceCatalog.allowedKeys
    var values: [String: Data]

    /// Pass the suite name when injecting suite-based defaults.
    @MainActor
    init(defaults: UserDefaults, domainName: String = ClientPreferences.domainName) throws {
        values = [:]
        let persistent = defaults.persistentDomain(forName: domainName) ?? [:]
        for key in Self.allowedKeys.sorted() {
            if let value = persistent[key] {
                values[key] = try Self.encode(value)
            }
        }
    }

    init(values: [String: Data]) { self.values = values }

    static func encode(_ value: Any) throws -> Data {
        // A wrapper permits scalar preferences as well as collections.
        try PropertyListSerialization.data(fromPropertyList: ["value": value], format: .binary, options: 0)
    }

    static func decode(_ data: Data) throws -> Any {
        guard let wrapper = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            as? [String: Any], wrapper.count == 1, let value = wrapper["value"] else {
            throw WallpaperBackupFailure(message: String(localized: "The backup contains an invalid preference value."))
        }
        return value
    }

    /// Validate at the restore boundary, rather than letting stores silently hydrate defaults.
    static func validate(_ value: Any, forKey key: String) throws {
        try WallpaperBackupPreferenceCatalog.validate(value, forKey: key)
    }
}
