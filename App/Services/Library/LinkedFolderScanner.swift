import Darwin
import Foundation

/// getattrlist(2): ATTR_CMNEXT_LINKID survives a remount on volumes advertising persistent
/// object IDs. It is not the inode. Birth time also distinguishes a reused link ID.
struct LinkedFolderSourceIdentity: Codable, Hashable, Sendable {
    let volume: String
    let linkID: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int

    static let volumeKeys: Set<URLResourceKey> = [.volumeSupportsPersistentIDsKey, .volumeUUIDStringKey]

    static func read(_ url: URL, values: URLResourceValues? = nil) -> Self? {
        let volumeValues = values ?? (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: volumeKeys))
        guard volumeValues?.volumeSupportsPersistentIDs == true, let volume = volumeValues?.volumeUUIDString,
              !volume.isEmpty else { return nil }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        attributes.forkattr = attrgroup_t(ATTR_CMNEXT_LINKID)
        let birthOffset = MemoryLayout<UInt32>.size
        let linkOffset = birthOffset + MemoryLayout<timespec>.size
        return withUnsafeTemporaryAllocation(byteCount: linkOffset + MemoryLayout<UInt64>.size, alignment: 4) { bytes in
            guard getattrlist(url.path, &attributes, bytes.baseAddress!, bytes.count,
                              UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0,
                  bytes.load(as: UInt32.self) == bytes.count else { return nil }
            let birth = bytes.loadUnaligned(fromByteOffset: birthOffset, as: timespec.self)
            let linkID = bytes.loadUnaligned(fromByteOffset: linkOffset, as: UInt64.self)
            guard linkID != 0, birth.tv_sec != 0 || birth.tv_nsec != 0 else { return nil }
            return Self(volume: volume, linkID: linkID, birthSeconds: birth.tv_sec, birthNanoseconds: birth.tv_nsec)
        }
    }
}

struct LinkedFolderPlaceholderVersion: Codable, Equatable, Sendable {
    let object: LinkedFolderSourceIdentity
    let changeSeconds: Int
    let changeNanoseconds: Int

    static func read(_ url: URL, values: URLResourceValues? = nil) -> Self? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK,
              let object = LinkedFolderSourceIdentity.read(url, values: values) else { return nil }
        return Self(object: object, changeSeconds: info.st_ctimespec.tv_sec, changeNanoseconds: info.st_ctimespec.tv_nsec)
    }
}

/// Looks at a linked folder. A seam so the coordinator's tests need no disk.
protocol LinkedFolderScanning: Sendable {
    func scan(_ folder: LinkedFolder) async -> LinkedFolderScan
}

/// Reads a linked folder's top level: every file the library can import and every Wallpaper Engine
/// project folder in it, with their size, modification date and file id. Reads metadata only.
struct LinkedFolderScanner: LinkedFolderScanning {
    private static let keys: Set<URLResourceKey> = LinkedFolderSourceIdentity.volumeKeys.union([
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey,
    ])

    func scan(_ folder: LinkedFolder) async -> LinkedFolderScan {
        Self.scanNow(folder, listNames: FileManager.default.contentsOfDirectory(atPath:))
    }

    static func scanNow(_ folder: LinkedFolder, listNames: (String) throws -> [String]) -> LinkedFolderScan {
        guard let expected = folder.sourceRoot, let url = Self.resolve(folder) else { return .unavailable }
        let scan = scanNow(at: url, expecting: expected, importedNames: folder.record.importedNames, listNames: listNames)
        guard case .unavailable = scan, folder.bookmark != nil, let moved = resolve(folder), moved.path != url.path,
              LinkedFolderDirectoryVersion.read(moved) != nil, LinkedFolderSourceIdentity.read(moved) == expected
        else { return scan }
        return .changedDuringScan
    }

    /// Where the folder is now. The bookmark follows a rename or a move on its disk; it is
    /// resolved without mounting anything or asking anything.
    private static func resolve(_ folder: LinkedFolder) -> URL? {
        guard let bookmark = folder.bookmark else { return folder.url }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return url.standardizedFileURL
    }

    static func scanNow(at folder: URL, expecting expected: LinkedFolderSourceIdentity? = nil,
                        importedNames: [String: String]? = nil,
                        listNames: (String) throws -> [String] = FileManager.default.contentsOfDirectory(atPath:)) -> LinkedFolderScan {
        guard let version = LinkedFolderDirectoryVersion.read(folder),
              let root = LinkedFolderSourceIdentity.read(folder), expected == nil || root == expected,
              let names = try? listNames(folder.path) else { return .unavailable }

        var items: [LinkedFolderScan.Item] = []
        var dependencies: [String: String] = [:]
        var present = Set<String>()
        var identities: [String: LinkedFolderSourceIdentity] = [:]
        var excludedSources = Set<LinkedFolderSourceIdentity>()
        var placeholders: [String: LinkedFolderPlaceholderVersion] = [:]
        var unverifiable = false
        func observePlaceholder(_ url: URL, values: URLResourceValues? = nil) {
            if let version = LinkedFolderPlaceholderVersion.read(url, values: values) {
                placeholders[url.lastPathComponent] = version
            } else {
                unverifiable = true
            }
        }
        for name in names.sorted() {
            let url = folder.appendingPathComponent(name)
            if let original = placeholderName(name) {
                present.insert(original)
                observePlaceholder(url)
                continue
            }
            // Listed is present, whatever reading it says: a file or project that cannot be read
            // is never taken for deleted.
            present.insert(name)
            guard let values = try? url.resourceValues(forKeys: keys) else { unverifiable = true; continue }
            guard values.isSymbolicLink != true else { continue }
            let isFolder = values.isDirectory == true
            guard isFolder || values.isRegularFile == true else { continue }
            if values.ubiquitousItemDownloadingStatus == .notDownloaded {
                observePlaceholder(url, values: values)
                continue
            }
            guard let source = LinkedFolderSourceIdentity.read(url, values: values) else { unverifiable = true; continue }
            guard !name.hasPrefix("."), var libraryID = WallpaperImportService.libraryID(forSourceNamed: name, isDirectory: isFolder)
            else { excludedSources.insert(source); continue }
            identities[name] = source
            guard let stamp = Self.stamp(at: url, source: source, values: values) else { continue }
            // A project copied from the Workshop under another name is filed under its item's id.
            if isFolder {
                guard let project = WallpaperImportService.projectSource(at: url) else { continue }
                libraryID = project.id
                dependencies[name] = project.dependency
            }
            items.append(.init(path: name, libraryID: libraryID, stamp: stamp))
        }
        if !dependencies.isEmpty {
            let stamps = Dictionary(items.map { ($0.path, $0.stamp) }, uniquingKeysWith: { first, _ in first })
            items = items.compactMap { item in
                guard let dependency = dependencies[item.path] else { return item }
                var item = item
                if let base = stamps[dependency], let source = base.source, let fingerprint = base.fingerprint {
                    item.stamp.presetBase = .init(name: dependency, sibling: .init(source: source, fingerprint: fingerprint))
                } else {
                    guard !present.contains(dependency) || canUseInstalledPresetBase(named: dependency, in: folder) else { return nil }
                    item.stamp.presetBase = .init(name: dependency, sibling: nil)
                }
                return item
            }
        }
        var contents = LinkedFolderScan.Contents(folder: folder, items: items, alsoPresent: present, identities: identities)
        if let importedNames, present.count > items.count {
            let readable = Set(items.compactMap(\.stamp.source))
            for name in Set(importedNames.values).subtracting(present)
            where !LinkedFolderRemoval.originalAllowsTrash(name, in: folder, readableSources: readable) {
                contents.unreadableOriginalNames.insert(name)
            }
        }
        guard let currentVersion = LinkedFolderDirectoryVersion.read(folder),
              LinkedFolderSourceIdentity.read(folder) == root else { return .unavailable }
        guard currentVersion == version else { return .changedDuringScan }
        contents.excludedSources = excludedSources
        contents.sourceRoot = root
        contents.placeholders = placeholders
        contents.hasUnverifiableSources = unverifiable
        contents.directoryVersion = version
        return .contents(contents)
    }

    static func canUseInstalledPresetBase(named name: String, in folder: URL) -> Bool {
        guard LinkedFolderRemoval.isAbsent(folder.appendingPathComponent(".\(name).icloud")) == true else { return false }
        let sibling = folder.appendingPathComponent(name, isDirectory: false)
        var info = stat()
        guard lstat(sibling.path, &info) == 0 else { return errno == ENOENT }
        if info.st_mode & S_IFMT == S_IFLNK { return true }
        guard info.st_mode & S_IFMT != S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0,
              let values = try? sibling.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]) else { return false }
        return values.ubiquitousItemDownloadingStatus != .notDownloaded
    }

    static func stamp(at url: URL, source: LinkedFolderSourceIdentity, values: URLResourceValues? = nil) -> LinkedFolderStamp? {
        guard let values = try? values ?? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys),
              values.isSymbolicLink != true, values.ubiquitousItemDownloadingStatus != .notDownloaded else { return nil }
        var stamp: LinkedFolderStamp
        if values.isDirectory == true {
            guard let project = projectStamp(url) else { return nil }
            stamp = project
        } else {
            guard values.isRegularFile == true else { return nil }
            stamp = LinkedFolderStamp(size: Int64(values.fileSize ?? 0), modified: values.contentModificationDate ?? .distantPast)
        }
        stamp.source = source
        return stamp
    }

    private static func placeholderName(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > ".icloud".count + 1 else { return nil }
        return String(name.dropFirst().dropLast(".icloud".count))
    }

    /// A Wallpaper Engine project folder's total size and newest modification date, which change
    /// whenever any of its files does, and a digest of every file's relative path, size, date and
    /// file id, which changes when two files swap names. Nil for a folder that is not a project.
    static func projectStamp(_ folder: URL) -> LinkedFolderStamp? {
        let keys = LinkedFolderSourceIdentity.volumeKeys.union([.isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
                                                               .ubiquitousItemDownloadingStatusKey])
        let manifest = folder.appendingPathComponent("project.json")
        guard (try? manifest.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys))
        else { return nil }
        var size: Int64 = 0
        var newest = Date.distantPast
        var lines: [String] = []
        let base = folder.standardizedFileURL.path.count + 1
        for case let file as URL in walker {
            guard placeholderName(file.lastPathComponent) == nil,
                  let values = try? file.resourceValues(forKeys: keys),
                  values.ubiquitousItemDownloadingStatus != .notDownloaded else { return nil }
            guard values.isRegularFile == true else { continue }
            guard let source = LinkedFolderSourceIdentity.read(file, values: values) else { return nil }
            let bytes = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            size += bytes
            if modified > newest { newest = modified }
            let relative = String(file.standardizedFileURL.path.dropFirst(base))
            lines.append("\(relative)\u{0}\(bytes)\u{0}\(LinkedFolderStamp.milliseconds(modified))\u{0}\(source.volume):\(source.linkID):\(source.birthSeconds):\(source.birthNanoseconds)")
        }
        // FNV-1a over the sorted lines: stable across launches, unlike `Hasher`.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in lines.sorted().joined(separator: "\n").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        return LinkedFolderStamp(size: size, modified: newest, fingerprint: String(hash, radix: 16))
    }
}
