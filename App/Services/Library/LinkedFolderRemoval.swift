import Darwin
import Foundation

struct LinkedFolderDirectoryVersion: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let changeSeconds: Int
    let changeNanoseconds: Int
    let modificationSeconds: Int
    let modificationNanoseconds: Int

    static func read(_ url: URL) -> Self? {
        var info = stat()
        guard !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }),
              lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              access(url.path, R_OK | X_OK) == 0,
              let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
              values.ubiquitousItemDownloadingStatus != .notDownloaded else { return nil }
        return Self(device: info.st_dev, inode: info.st_ino, changeSeconds: info.st_ctimespec.tv_sec,
                    changeNanoseconds: info.st_ctimespec.tv_nsec, modificationSeconds: info.st_mtimespec.tv_sec,
                    modificationNanoseconds: info.st_mtimespec.tv_nsec)
    }
}

struct LinkedFolderRemoval: Sendable {
    let folder: URL
    let sourceRoot: LinkedFolderSourceIdentity?
    let directoryVersion: LinkedFolderDirectoryVersion?
    let departures: [String: [String]]
    let replacements: Set<String>
    private let importedNames: [String: String]?
    private let readableSources: Set<LinkedFolderSourceIdentity>
    let destinations: [String: LinkedFolderDestinationIdentity]

    init(link: LinkedFolder, scan: LinkedFolderScan.Contents) {
        folder = scan.folder
        sourceRoot = link.sourceRoot
        directoryVersion = !scan.hasUnidentifiedSources && scan.sourceRoot == sourceRoot ? scan.directoryVersion : nil
        departures = Dictionary(grouping: link.record.entries.filter { $0.owned && $0.state == .leaving },
                                by: \.libraryID).mapValues { $0.map(\.path) }
        replacements = scan.eligibleReplacements(in: link.record)
        importedNames = link.record.importedNames
        readableSources = replacements.isEmpty ? [] : Set(scan.items.compactMap(\.stamp.source))
        destinations = link.destinations ?? [:]
    }

    func sourceStillAllowsTrash(_ id: String) -> Bool {
        sourceStillMatchesScan && departedNamesAreAbsent(id)
    }

    var sourceStillMatchesScan: Bool {
        guard let directoryVersion, let sourceRoot else { return false }
        return LinkedFolderDirectoryVersion.read(folder) == directoryVersion && LinkedFolderSourceIdentity.read(folder) == sourceRoot
    }

    func departedNamesAreAbsent(_ id: String) -> Bool {
        if let names = departures[id], !names.allSatisfy({ Self.originalAllowsTrash($0, in: folder) }) { return false }
        if replacements.contains(id), let name = importedNames?[id] {
            return Self.originalAllowsTrash(name, in: folder, readableSources: readableSources)
        }
        return departures[id] != nil || replacements.contains(id)
    }

    static func originalAllowsTrash(_ name: String, in folder: URL, readableSources: Set<LinkedFolderSourceIdentity> = []) -> Bool {
        guard !name.isEmpty, !name.contains("/"), !name.utf8.contains(0), name != ".", name != "..",
              isAbsent(folder.appendingPathComponent(".\(name).icloud")) == true else { return false }
        let original = folder.appendingPathComponent(name)
        guard let absent = isAbsent(original) else { return false }
        if absent { return true }
        guard !readableSources.isEmpty, let object = LinkedFolderSourceIdentity.read(original) else { return false }
        return readableSources.contains(object)
    }

    static func isAbsent(_ url: URL) -> Bool? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        return errno == ENOENT ? true : nil
    }
}

actor LinkedFolderRemovalPreflight {
    private let removeSceneStorage: @Sendable (String) throws -> Void

    init(removeSceneStorage: @escaping @Sendable (String) throws -> Void = {
        try WallpaperDeletionService.forgetSceneStorage(id: $0)
    }) {
        self.removeSceneStorage = removeSceneStorage
    }

    func check(_ ids: [String], removal: LinkedFolderRemoval, library: URL) -> (due: [String], retired: [String]) {
        var due: [String] = []
        var retired: [String] = []
        guard removal.sourceStillMatchesScan else { return ([], []) }
        for id in ids {
            guard removal.departedNamesAreAbsent(id) else { continue }
            guard let expected = removal.destinations[id] else { retired.append(id); continue }
            guard let actual = LinkedFolderDestinationIdentity.read(library.appendingPathComponent(id)) else { continue }
            if actual == expected { due.append(id) } else { retired.append(id) }
        }
        return (due, retired)
    }

    struct Cleanup: Sendable {
        let version: LinkedFolderDirectoryVersion?
        var absent = Set<String>()
        var occupied = Set<String>()
        var removedSceneStorage = Set<String>()
        var firstError: Error?
    }

    func prepareCleanup(_ ids: Set<String>, removingSceneStorage storageIDs: Set<String>, library: URL) -> Cleanup {
        var result = Cleanup(version: LinkedFolderDirectoryVersion.read(library))
        guard let version = result.version else { return result }
        for id in ids {
            guard !id.isEmpty, !id.contains("/"), !id.contains("\\"), id != ".", id != ".." else {
                result.occupied.insert(id)
                continue
            }
            switch LinkedFolderRemoval.isAbsent(library.appendingPathComponent(id)) {
            case true:
                result.absent.insert(id)
                guard storageIDs.contains(id), LinkedFolderDirectoryVersion.read(library) == version else { continue }
                do {
                    try removeSceneStorage(id)
                    result.removedSceneStorage.insert(id)
                } catch {
                    result.firstError = result.firstError ?? error
                }
            case false: result.occupied.insert(id)
            default: break
            }
        }
        return result
    }
}

struct LinkedFolderRemovalResult {
    var retired: [String] = []
    var failure: String?
}
