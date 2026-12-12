import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// A still of each installed wallpaper as it really looks, for the places that draw a wallpaper
/// larger than its preview file allows: a Workshop preview is often a 256 px GIF, which the
/// wallpaper carousel's focused card would stretch several times over.
///
/// The stills cost no rendering of their own. A desktop poster is the renderer's final pixels,
/// which `DesktopWallpaperSync` already reads back once a wallpaper has settled on a display;
/// `keepDesktopPoster` scales that JPEG down and keeps it under the wallpaper's id. A wallpaper
/// that was never on a desktop can be given a frame made for it instead (`keepFrame`): one read
/// from a video's own file, the picture a still-image wallpaper shows, or one a scene drew off
/// screen (`WallpaperStillBaker`). A later desktop poster replaces it.
///
/// One JPEG per wallpaper under `<support>/Cache/WallpaperStills/`, at most `longSide` pixels on
/// its long side, kept across launches and forgotten when the wallpaper leaves the library
/// (`retain`). A still can be older than the wallpaper's current look, after an update of its
/// files or a change of its properties, until the wallpaper next settles on a desktop.
@MainActor
@Observable
final class WallpaperStillStore {
    /// Where a wallpaper's still is and a number that moves when the still is replaced, so an
    /// image cache takes the replacement for a different picture.
    struct Still: Equatable, Hashable, Sendable {
        var file: URL
        var stamp: UInt64
    }

    /// The long side of a kept still, in pixels: enough for the carousel's focused card on a
    /// large display.
    nonisolated static let longSide = 1600
    nonisolated static let fileExtension = "jpg"
    /// The largest poster read, so a damaged or foreign file cannot ask for an unbounded decode.
    nonisolated static let maximumBytes = 64 * 1024 * 1024
    /// The longest side of a still-image wallpaper's picture a still is made from. The packagers
    /// show a larger picture from a copy of `StillImageWallpaper.displayPixels`.
    nonisolated static let maximumPictureSide = 16384

    /// What a frame's maker throws for a wallpaper whose files hold no picture of it, such as a
    /// web page that is not a still image. Nothing went wrong, so nothing is logged.
    struct NoFrame: Error {}

    /// Moves whenever a still was added, replaced or forgotten; reading it inside observation
    /// tracking follows the store.
    private(set) var revision: UInt64 = 0

    @ObservationIgnored private let folder: @Sendable () -> URL
    @ObservationIgnored private let fileManager: FileManager
    /// The stills on disk by file name, read from the folder on first use.
    @ObservationIgnored private var index: [String: UInt64]?
    /// The hash of the desktop poster each wallpaper's still was last made from, in this run: the
    /// same poster settling again writes nothing.
    @ObservationIgnored private var posterDigests: [String: Data] = [:]
    /// Writes take turns, so two stills of one wallpaper land in the order they were asked for.
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var lastStamp: UInt64 = 0

    init(
        folder: @escaping @Sendable () -> URL = { ClientPaths.wallpaperStillCacheURL },
        fileManager: FileManager = .default
    ) {
        self.folder = folder
        self.fileManager = fileManager
    }

    // MARK: Reading

    /// The still of `wallpaperID`, or nil when none was kept. Answers from memory.
    func still(for wallpaperID: String) -> Still? {
        _ = revision
        let name = Self.fileName(for: wallpaperID)
        guard let stamp = loadedIndex()[name] else { return nil }
        return Still(file: folder().appendingPathComponent(name), stamp: stamp)
    }

    var count: Int { loadedIndex().count }

    /// Resolves once every write asked for so far has landed, so a test never sleeps for one.
    func settled() async {
        while let writer {
            await writer.value
            if self.writer == writer { self.writer = nil }
        }
    }

    // MARK: Writing

    /// Keeps a settled desktop poster of `wallpaperID`, scaled down, in place of the still it
    /// had. The same poster as the last one kept for the wallpaper in this run is not written
    /// again.
    func keepDesktopPoster(_ poster: Data, of wallpaperID: String) {
        guard !poster.isEmpty, poster.count <= Self.maximumBytes else { return }
        enqueue { store in
            let digest = await Task.detached(priority: .utility) { Data(SHA256.hash(data: poster)) }.value
            guard store.posterDigests[wallpaperID] != digest else { return }
            guard await store.write(wallpaperID, { try Self.scaled(poster) }) else { return }
            store.posterDigests[wallpaperID] = digest
        }
    }

    /// Gives `wallpaperID` a frame made for it, unless it already has a still: a desktop poster
    /// shows the wallpaper as it is drawn on a display, which a frame made aside cannot better.
    /// `frame` runs off the main actor and returns a picture ImageIO reads (a frame of a video's
    /// file, a still image's picture, a scene drawn off screen); one that throws keeps the
    /// wallpaper without a still. The task ends once the frame is kept or given up.
    @discardableResult
    func keepFrame(of wallpaperID: String, frame: @escaping @Sendable () async throws -> Data) -> Task<Void, Never> {
        enqueue { store in
            guard store.still(for: wallpaperID) == nil else { return }
            let picture: Data
            do {
                picture = try await Task.detached(priority: .utility) { try await frame() }.value
            } catch is NoFrame {
                return
            } catch {
                AppLog.info("wallpaper still: no frame of \(wallpaperID): \(error.localizedDescription)")
                return
            }
            guard store.still(for: wallpaperID) == nil else { return }
            await store.write(wallpaperID) { try Self.scaled(picture) }
        }
    }

    /// Forgets the stills of every wallpaper not in `wallpaperIDs`, on disk too.
    func retain(wallpaperIDs: Set<String>) {
        let kept = Set(wallpaperIDs.map(Self.fileName(for:)))
        let stale = loadedIndex().keys.filter { !kept.contains($0) }
        guard !stale.isEmpty else { return }
        for name in stale {
            index?[name] = nil
            try? fileManager.removeItem(at: folder().appendingPathComponent(name))
        }
        posterDigests = posterDigests.filter { wallpaperIDs.contains($0.key) }
        revision &+= 1
    }

    // MARK: Helpers

    @discardableResult
    private func enqueue(_ work: @escaping @MainActor (WallpaperStillStore) async -> Void) -> Task<Void, Never> {
        let previous = writer
        let next = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
        writer = next
        return next
    }

    /// Makes the still off the main actor, writes it atomically and records it. Returns whether
    /// it was kept.
    @discardableResult
    private func write(_ wallpaperID: String, _ make: @escaping @Sendable () throws -> Data) async -> Bool {
        let name = Self.fileName(for: wallpaperID)
        let folder = folder()
        do {
            try await Task.detached(priority: .utility) {
                let still = try make()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try still.write(to: folder.appendingPathComponent(name), options: .atomic)
            }.value
        } catch {
            AppLog.warn("wallpaper still: could not keep the still of \(wallpaperID): \(error.localizedDescription)")
            return false
        }
        _ = loadedIndex()
        index?[name] = nextStamp()
        revision &+= 1
        return true
    }

    /// A stamp later than every one given out or read from disk, in milliseconds since 1970.
    private func nextStamp() -> UInt64 {
        lastStamp = max(lastStamp &+ 1, UInt64(max(0, Date().timeIntervalSince1970 * 1000)))
        return lastStamp
    }

    private func loadedIndex() -> [String: UInt64] {
        if let index { return index }
        var found: [String: UInt64] = [:]
        let files = (try? fileManager.contentsOfDirectory(
            at: folder(), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        for file in files where file.pathExtension == Self.fileExtension {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let stamp = UInt64(max(0, (modified?.timeIntervalSince1970 ?? 0) * 1000))
            found[file.lastPathComponent] = stamp
            lastStamp = max(lastStamp, stamp)
        }
        index = found
        return found
    }

    /// Named by a hash, since a wallpaper id is not guaranteed to be a safe file name.
    nonisolated static func fileName(for wallpaperID: String) -> String {
        SHA256.hash(data: Data(wallpaperID.utf8)).map { String(format: "%02x", $0) }.joined() + "." + fileExtension
    }

    /// A frame of the video wallpaper in `folder` as a JPEG, read without playing it. Throws for
    /// a wallpaper that is not a video, or whose clip the system cannot decode.
    nonisolated static func videoFrame(ofWallpaperIn folder: URL) async throws -> Data {
        let project = LibraryResolution.readObject(folder.appendingPathComponent("project.json")) ?? [:]
        guard (project["type"] as? String)?.lowercased() == "video",
              let video = LibraryResolution.localFile(project["file"], folder: folder)
        else { throw VideoPoster.Failure(reason: "the wallpaper has no video file") }
        return try await VideoPoster.jpeg(of: video, maxPixelSize: longSide)
    }

    /// The picture the still-image wallpaper `wallpaperID` in `library` shows, as its file's
    /// bytes, read without loading its page. Only a package this app made is read
    /// (`StillImagePageUpgrade.inspect`): its page is the app's own template around one image
    /// inside the wallpaper's folder. Any other wallpaper throws `NoFrame`.
    nonisolated static func picture(ofWallpaper wallpaperID: String, in library: URL) throws -> Data {
        let folder = library.appendingPathComponent(wallpaperID, isDirectory: true)
        guard let shown = try StillImagePageUpgrade.inspect(wallpaperID: wallpaperID, project: folder, library: library),
              let size = shown.imagePixelSize, max(size.width, size.height) <= CGFloat(maximumPictureSide)
        else { throw NoFrame() }
        return try Data(contentsOf: folder.appendingPathComponent(shown.imageFile), options: .mappedIfSafe)
    }

    /// `image`, a JPEG or any picture ImageIO reads, as a JPEG no larger than `longSide`.
    nonisolated static func scaled(_ image: Data, longSide: Int = longSide) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithData(image as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw VideoPoster.Failure(reason: "the picture could not be decoded") }
        return try VideoPoster.encode(scaled)
    }
}
