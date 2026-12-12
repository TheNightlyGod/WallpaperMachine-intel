import Foundation

protocol LinkedFolderStoring: Sendable {
    var file: URL { get }
    func load() throws -> [LinkedFolder]
    func save(_ folders: [LinkedFolder]) async throws
}

/// Keeps the linked folders and their records in `LinkedFolders.json` in the app-support folder.
struct LinkedFolderStore: LinkedFolderStoring {
    static let fileName = "LinkedFolders.json"

    struct CopiedDirectory: Codable, Equatable, Sendable {
        let source: LinkedFolderDestinationIdentity
        let destination: LinkedFolderDestinationIdentity
    }

    private struct Relocation: Codable {
        let target: StorageLocation?
        let copies: [String: CopiedDirectory]
    }

    private struct File: Codable {
        var version = 1
        var folders: [LinkedFolder]
        var relocation: Relocation?
    }

    let file: URL

    init(file: URL = ClientPaths.linkedFoldersURL) {
        self.file = file
    }

    /// The saved links; none when nothing was saved yet. A file that is there but cannot be read
    /// throws, and the coordinator then saves nothing over it. One that reads but does not decode
    /// is set aside as `LinkedFolders.unreadable.json`, so the links it held can still be recovered.
    func load() throws -> [LinkedFolder] {
        let saved: File
        do {
            guard let contents = try contents() else { return [] }
            saved = contents
        } catch let error as DecodingError {
            AppLog.warn("linked folders: \(file.lastPathComponent) could not be read (\(error.localizedDescription)); starting without links")
            let aside = file.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: aside)
            try FileManager.default.moveItem(at: file, to: aside)
            return []
        }
        return try activeFolders(saved)
    }

    private func contents() throws -> File? {
        do {
            return try JSONDecoder().decode(File.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func activeFolders(_ saved: File) throws -> [LinkedFolder] {
        var folders = saved.folders
        if let relocation = saved.relocation,
           try StorageLocation.choice(support: file.deletingLastPathComponent()) == relocation.target {
            for index in folders.indices {
                for (id, receipt) in folders[index].destinations ?? [:] {
                    if let copy = relocation.copies[id], copy.source == receipt {
                        folders[index].destinations?[id] = copy.destination
                    }
                }
            }
        }
        return folders
    }

    func save(_ folders: [LinkedFolder]) throws {
        try write(File(folders: folders))
    }

    func prepareRelocation(_ copies: [String: CopiedDirectory], from source: URL, to destination: URL,
                           target: StorageLocation?) throws {
        let saved: File
        do {
            guard let contents = try contents() else { return }
            saved = contents
        } catch is DecodingError {
            return
        }
        let folders = try activeFolders(saved)
        var verified: [String: CopiedDirectory] = [:]
        for folder in folders {
            for (id, receipt) in folder.destinations ?? [:] {
                guard let copy = copies[id], copy.source == receipt,
                      LinkedFolderDestinationIdentity.read(source.appendingPathComponent(id)) == receipt,
                      LinkedFolderDestinationIdentity.read(destination.appendingPathComponent(id)) == copy.destination else { continue }
                verified[id] = copy
            }
        }
        guard !verified.isEmpty || saved.relocation != nil else { return }
        let relocation = verified.isEmpty ? nil : Relocation(target: target, copies: verified)
        try write(File(folders: folders, relocation: relocation))
    }

    private func write(_ contents: File) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(contents).write(to: file, options: .atomic)
    }
}
