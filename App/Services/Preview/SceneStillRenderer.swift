import AppKit
import QuartzCore

/// One frame of a scene wallpaper, drawn off screen: the private renderer the Preview window uses
/// (`SceneWallpaperPreviewSurface`), in a view that is in no window, played past its intro and
/// asked for its final pixels the way a desktop poster is (`DesktopPosterGrab`). The desktop, its
/// windows and the wallpapers on it are not touched, and the renderer is gone when the frame is
/// back.
///
/// It is what `WallpaperStillBaker` renders a still with, one scene at a time.
@MainActor
enum SceneStillRenderer {
    struct Configuration: Sendable {
        /// The frame's size in pixels.
        var size = CGSize(width: 1600, height: 900)
        /// How long a scene has to draw its first frame; a large one compiles shaders first.
        var readyTimeout: Duration = .seconds(45)
        /// How long it plays after its first frame before the frame is taken, past an intro or a
        /// fade-in from black.
        var settle: Duration = .seconds(3)
        /// How long the renderer has to answer the request for its frame.
        var answerTimeout: Duration = .seconds(10)
    }

    struct Failure: LocalizedError, Equatable {
        let reason: String
        var errorDescription: String? { reason }
    }

    /// A JPEG of `request`'s scene, muted. Throws when the scene fails to load, draws nothing in
    /// time or draws a blank frame, and `CancellationError` when the task is cancelled; the
    /// renderer is stopped in every case.
    static func jpeg(
        of request: WallpaperPreviewRequest, configuration: Configuration = .init(),
        center: NotificationCenter = .default
    ) async throws -> Data {
        guard request.kind == .scene else { throw Failure(reason: "not a scene") }
        // A shader cache of its own, removed afterwards: a still is made once, and a cache kept
        // for every wallpaper would outgrow the stills themselves.
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperMachine-still-\(UUID().uuidString)", isDirectory: true)
        let surface = SceneWallpaperPreviewSurface(request: request, cacheURL: cache)
        surface.view.frame = CGRect(origin: .zero, size: configuration.size)
        defer {
            surface.stop()
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: cache) }
        }
        let ready = StillRenderReady()
        surface.onReady = { ready.finish(nil) }
        surface.onFailure = { ready.finish(Failure(reason: $0)) }
        try await surface.start()
        try await ready.wait(
            timeout: configuration.readyTimeout, orThrow: Failure(reason: "the scene did not draw in time"))
        try await Task.sleep(for: configuration.settle)
        guard let layer = surface.frameLayer else { throw Failure(reason: "the renderer has no layer") }
        let grab = DesktopPosterGrab(center: center, contextPrefix: "still-bake", acceptsOtherRequests: false)
        let frame = await withTaskCancellationHandler {
            await grab.run(on: layer, timeout: configuration.answerTimeout) { try await Task.sleep(for: $0) }
        } onCancel: {
            Task { @MainActor in grab.cancel() }
        }
        try Task.checkCancellation()
        guard let frame else { throw Failure(reason: "the scene gave no frame") }
        return try await Task.detached(priority: .utility) {
            guard let image = frame.cgImage(), !DesktopWallpaperFrames.isBlank(image) else {
                throw Failure(reason: "the scene drew a blank frame")
            }
            return try VideoPoster.encode(image)
        }.value
    }
}

/// What a still's renderer waits for before it takes the frame: the wallpaper's first frame, its
/// failure or the end of the wait, whichever comes first.
@MainActor
final class StillRenderReady {
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    private var deadline: Task<Void, Never>?

    func finish(_ error: Error?) {
        guard result == nil else { return }
        let outcome: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
        result = outcome
        deadline?.cancel()
        deadline = nil
        continuation?.resume(with: outcome)
        continuation = nil
    }

    func wait(timeout: Duration, orThrow late: any Error) async throws {
        if let result { return try result.get() }
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.finish(late)
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let result {
                    continuation.resume(with: result)
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(CancellationError()) }
        }
    }
}
