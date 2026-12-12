import Foundation

enum WallpaperDeletionService {
    static func wallpaperURL(id: String, library: URL) throws -> URL {
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/"), !id.contains("\\") else {
            throw failure(String(localized: "Invalid wallpaper ID. Nothing was deleted."))
        }
        let item = library.appendingPathComponent(id, isDirectory: true)
        let notManaged = String(localized: "This wallpaper is not a folder in the managed library. Nothing was deleted.")
        // A symbolic link is never followed: only a real directory directly inside the library qualifies.
        guard let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true,
              item.resolvingSymlinksInPath().deletingLastPathComponent().path
                == library.resolvingSymlinksInPath().path else {
            throw failure(notManaged)
        }
        return item
    }

    /// Trashes the wallpaper's folder, then deletes its scene scripts' saved `localStorage`
    /// (`<sceneStorage>/<id>`) and the playable copies of its video (`DerivedVideoCache`), which
    /// belong to the wallpaper and go with it.
    static func moveToTrash(id: String, library: URL,
                            sceneStorage: URL = ClientPaths.sceneStorageURL,
                            derivedVideos: DerivedVideoCache = .shared,
                            recycle: (URL) throws -> Void = { url in
                                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                            }) throws {
        let folder = try wallpaperURL(id: id, library: library)
        try recycle(folder)
        derivedVideos.removeCopies(under: folder)
        try forgetSceneStorage(id: id, sceneStorage: sceneStorage)
    }

    static func forgetSceneStorage(id: String, sceneStorage: URL = ClientPaths.sceneStorageURL) throws {
        let storage = sceneStorage.appendingPathComponent(id, isDirectory: true)
        do { try FileManager.default.removeItem(at: storage) }
        catch CocoaError.fileNoSuchFile {}
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "WallpaperMachine.Deletion", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}

/// Outcome of a batch deletion; ids keep the order they were requested in.
struct WallpaperDeletionReport {
    var deleted: [String] = []
    var failures: [(id: String, error: Error)] = []
    var playbackFailures: [(display: String, error: Error)] = []

    var playbackError: Error? {
        guard !playbackFailures.isEmpty else { return nil }
        let details = playbackFailures.map { "\($0.display): \($0.error.localizedDescription)" }.joined(separator: "; ")
        return NSError(domain: "WallpaperMachine.Deletion", code: 2,
            userInfo: [NSLocalizedDescriptionKey: String(localized: "Playback could not be restored: \(details)")])
    }
}
