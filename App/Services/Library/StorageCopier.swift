import Darwin
import Foundation

/// Makes one folder tree an exact copy of another for a library move (`StorageMoveService`):
/// what is missing or changed is copied, what is gone is removed, and a file that has the same size
/// and modification time is left alone, so a second pass over a finished copy only reads metadata.
///
/// Files are copied with their metadata (`copyfile`), so times survive and the next pass sees them
/// as unchanged; links and folders are recreated, and anything else (a socket, a pipe) is skipped.
/// Cancellation is honoured within a file, so a large video does not hold it up.
final class StorageCopier {
    private(set) var copiedBytes: Int64 = 0
    /// Whether an entry that disappears while it is read is skipped rather than failing the copy.
    private let tolerant: Bool
    private let onProgress: (Int64) -> Void
    private let didCreateDirectory: ((URL, URL) -> Void)?
    private var reported: Int64 = 0
    /// Progress is passed on in steps of this many bytes, not once per chunk `copyfile` writes.
    private static let reportStep: Int64 = 8 * 1024 * 1024

    init(tolerant: Bool, didCreateDirectory: ((URL, URL) -> Void)? = nil, onProgress: @escaping (Int64) -> Void = { _ in }) {
        self.tolerant = tolerant
        self.didCreateDirectory = didCreateDirectory
        self.onProgress = onProgress
    }

    /// Mirrors `source` onto `destination`. A missing `source` removes `destination`.
    func mirror(_ source: URL, to destination: URL, replacing: Bool = true) throws {
        try Task.checkCancellation()
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            let code = errno
            guard code == ENOENT else { throw Self.failure(code, source) }
            if replacing { try removeIfPresent(destination) }
            return
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            if try ensureDirectory(destination, replacing: replacing) { didCreateDirectory?(source, destination) }
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: source.path)
            } catch where tolerant && !FileManager.default.fileExists(atPath: source.path) {
                return
            }
            try mirror(names.map { source.appendingPathComponent($0, isDirectory: false) }, into: destination)
        case S_IFREG:
            if replacing, Self.matches(destination, info) { return }
            try copyFile(source, to: destination, size: Int64(info.st_size), replacing: replacing)
        case S_IFLNK:
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: source.path)
            if replacing {
                if (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) == target { return }
                try removeIfPresent(destination)
            }
            try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
        default:
            AppLog.warn("storage move: skipped \(source.path), which is neither a file, a folder nor a link")
        }
    }

    /// Each spelling staged by an earlier pass can be updated once. For every other entry the
    /// destination filesystem's exclusive create or rename decides whether its name is distinct.
    func mirror(_ entries: [URL], into destination: URL) throws {
        let existing = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        let names = Set(entries.map { Data($0.lastPathComponent.utf8) })
        var replaceable = Set<Data>()
        for name in existing {
            let spelling = Data(name.utf8)
            if names.contains(spelling) {
                replaceable.insert(spelling)
            } else {
                try FileManager.default.removeItem(at: destination.appendingPathComponent(name))
            }
        }
        for entry in entries {
            let name = entry.lastPathComponent
            try mirror(entry, to: destination.appendingPathComponent(name), replacing: replaceable.remove(Data(name.utf8)) != nil)
        }
    }

    /// The bytes of the regular files under `roots`, for the progress bar and the free-space check.
    static func bytes(in roots: [URL]) -> Int64 {
        var total: Int64 = 0
        for root in roots {
            var info = stat()
            guard lstat(root.path, &info) == 0 else { continue }
            if info.st_mode & S_IFMT == S_IFREG { total += Int64(info.st_size); continue }
            guard let walker = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [])
            else { continue }
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true else { continue }
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: Entries

    /// Same size and the same modification time, to the microsecond `copyfile` keeps.
    private static func matches(_ destination: URL, _ source: stat) -> Bool {
        var info = stat()
        guard lstat(destination.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return info.st_size == source.st_size && info.st_mtimespec.tv_sec == source.st_mtimespec.tv_sec
            && info.st_mtimespec.tv_nsec / 1000 == source.st_mtimespec.tv_nsec / 1000
    }

    private func ensureDirectory(_ url: URL, replacing: Bool) throws -> Bool {
        var info = stat()
        if replacing, lstat(url.path, &info) == 0 {
            if info.st_mode & S_IFMT == S_IFDIR { return false }
            try FileManager.default.removeItem(at: url)
        }
        if mkdir(url.path, 0o777) == 0 { return true }
        if errno == ENOENT {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if mkdir(url.path, 0o777) == 0 { return true }
        }
        let code = errno
        if replacing, code == EEXIST, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { return false }
        throw Self.failure(code, url)
    }

    private func removeIfPresent(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let code = errno
            if code == ENOENT { return }
            throw Self.failure(code, url)
        }
        try FileManager.default.removeItem(at: url)
    }

    /// Copies beside the destination and renames over it, so an interrupted copy never leaves a
    /// half-written file that a later pass would take for a finished one.
    private func copyFile(_ source: URL, to destination: URL, size: Int64, replacing: Bool) throws {
        var info = stat()
        if replacing, lstat(destination.path, &info) == 0, info.st_mode & S_IFMT != S_IFREG {
            try FileManager.default.removeItem(at: destination)
        }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".wmcopy-\(UUID().uuidString)")
        defer { unlink(temporary.path) }
        let progress = CopyProgress(base: copiedBytes) { [unowned self] in report($0) }
        let context = Unmanaged.passRetained(progress)
        defer { context.release() }
        guard let state = copyfile_state_alloc() else { throw Self.failure(ENOMEM, source) }
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(Self.callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context.toOpaque())
        if copyfile(source.path, temporary.path, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_NOFOLLOW)) != 0 {
            let code = errno
            if progress.cancelled { throw CancellationError() }
            if tolerant, !FileManager.default.fileExists(atPath: source.path) { return }
            throw Self.failure(code, source)
        }
        guard renamex_np(temporary.path, destination.path, replacing ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            throw Self.failure(errno, destination)
        }
        copiedBytes += size
        report(copiedBytes)
    }

    private func report(_ bytes: Int64) {
        guard bytes - reported >= Self.reportStep else { return }
        reported = bytes
        onProgress(bytes)
    }

    private static func failure(_ code: Int32, _ url: URL) -> StorageMoveError {
        StorageMoveError(String(localized: "Could not copy “\(url.lastPathComponent)”: \(String(cString: strerror(code)))."))
    }

    /// Reports the bytes of the file being copied and stops when the task is cancelled. `copyfile`
    /// calls it on the copying thread, inside the task.
    private static let callback: copyfile_callback_t = { what, stage, state, _, _, context in
        guard let context else { return COPYFILE_CONTINUE }
        let progress = Unmanaged<CopyProgress>.fromOpaque(context).takeUnretainedValue()
        if Task.isCancelled {
            progress.cancelled = true
            return COPYFILE_QUIT
        }
        if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let state {
            var copied: off_t = 0
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                progress.report(progress.base + Int64(copied))
            }
        }
        return COPYFILE_CONTINUE
    }

    private final class CopyProgress {
        let base: Int64
        let report: (Int64) -> Void
        var cancelled = false

        init(base: Int64, report: @escaping (Int64) -> Void) {
            self.base = base
            self.report = report
        }
    }
}
