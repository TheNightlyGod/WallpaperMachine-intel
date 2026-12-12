import XCTest

@testable import WallpaperMachine

/// What a library wallpaper must have before any display changes to it. A scene's entry is
/// checked where it lives; the shared resources it also needs are read from wherever this Mac
/// has them installed, so the scenes that pass here stand them in under a home of their own.
@MainActor
final class WallpaperPlaybackPreflightTests: XCTestCase {
    private var library: URL!

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-preflight-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: library)
    }

    func testAVideoWithoutAPlayableFileAndAPageWithoutItsEntryAreRefused() async throws {
        try write(["type": "Video", "file": "clip.mp4"])
        await assertFailure(.undecodableVideo)
        try Data().write(to: library.appendingPathComponent("item/clip.mp4"))
        await assertFailure(.undecodableVideo, "an empty file is not a video")

        try write(["type": "web", "file": "index.html"])
        await assertFailure(.missingWebEntry)
        try write(["type": "web"])
        await assertFailure(.missingWebEntry, "a page names its entry")
    }

    func testAPlayableVideoAPresentPageAndOtherKindsPass() async throws {
        try write(["type": "video", "file": "clip.mp4"])
        try Data(repeating: 1, count: 64).write(to: library.appendingPathComponent("item/clip.mp4"))
        try await check()

        try write(["type": "web", "file": "index.html"])
        try Data("<html></html>".utf8).write(to: library.appendingPathComponent("item/index.html"))
        try await check()

        try write(["type": "application", "file": "app.exe"])
        try await check()
        try write([:])
        try await check()
    }

    func testASceneWithoutAPackageOrSceneFileIsRefusedBeforeItsResourcesAreRead() async throws {
        try write(["type": "scene", "file": "app_wallpaper.exe"])
        try Data("MZ".utf8).write(to: library.appendingPathComponent("item/app_wallpaper.exe"))
        await assertFailure(.missingSceneEntry)
    }

    /// An entry called `project` resolves to `project.json`, and the file of that name in the folder
    /// is the manifest itself, which holds no scene.
    func testAScenesOwnManifestIsNotItsSceneFile() async throws {
        try write(["type": "scene", "file": "project.exe"])
        try Data("MZ".utf8).write(to: library.appendingPathComponent("item/project.exe"))
        await assertFailure(.missingSceneEntry)
    }

    /// The other side of that refusal: a scene that brings its package or its scene file, under the
    /// name the renderer resolves from its manifest, is never held back for its entry.
    func testASceneThatBringsItsPackageOrSceneFilePasses() async throws {
        let resources = try installSharedResources()
        let scenes: [(manifest: [String: String], file: String)] = [
            (["type": "scene", "file": "scene.json"], "scene.pkg"),
            (["type": "scene", "file": "scene.json"], "scene.json"),
            (["type": "scene"], "scene.pkg"),
            (["type": "Scene", "file": "main"], "main.json"),
            (["type": "scene", "file": "custom.json"], "custom.pkg"),
            (["type": "scene", "file": "scene.v1 final"], "scene.pkg"),
            (["type": "scene", "file": "project.exe"], "project.pkg"),
            (["type": "scene", "file": "sub/project.exe"], "sub/project.json"),
        ]
        for scene in scenes {
            let folder = library.appendingPathComponent("item", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try write(scene.manifest)
            let file = folder.appendingPathComponent(scene.file)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("content".utf8).write(to: file)
            do { try await check() } catch {
                XCTFail("\(scene.manifest) holding \(scene.file) was refused: \(error)")
            }
        }
        XCTAssertEqual(getenv("WALLPAPER_MACHINE_ASSETS_ROOT").map { String(cString: $0) }, resources.path,
                       "the renderer is pointed at the resources the scene was checked against")
    }

    func testAVideoFormatNothingPlaysIsARefusalThatNamesIt() async throws {
        try write(["type": "video", "file": "clip.mp4"])
        try Data(repeating: 1, count: 64).write(to: library.appendingPathComponent("item/clip.mp4"))
        do {
            try await check { _ in .unsupported(.init(container: "MP4", codec: "AV1"), .needsHardwareAV1Decode) }
            XCTFail("an AV1 clip without hardware decode passed")
        } catch let error as WallpaperActionError {
            XCTAssertTrue(error.localizedDescription.contains("AV1"), error.localizedDescription)
        }
    }

    func testAMissingOversizedOrUnreadableManifestFails() async throws {
        await assertThrows("no project.json")
        let folder = library.appendingPathComponent("item", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appendingPathComponent("project.json"))
        await assertThrows("not JSON")
        try Data(count: WallpaperPlaybackPreflight.manifestByteLimit + 1)
            .write(to: folder.appendingPathComponent("project.json"))
        do {
            try await check()
            XCTFail("an oversized manifest was read")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadTooLarge)
        }
    }

    // MARK: - helpers

    /// Stands in for the shared scene resources under a home and preferences of this test's own,
    /// and puts the environment back afterwards: a scene that passes exports the folder it was
    /// checked against to the renderer.
    private func installSharedResources() throws -> URL {
        let suite = try TemporaryDefaults.make(for: self).suite
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-preflight-home-\(UUID().uuidString)", isDirectory: true)
        let names = ["WALLPAPER_MACHINE_HOME", "WALLPAPER_MACHINE_ASSETS_ROOT", ClientPreferences.suiteEnvironmentKey]
        let saved = names.map { name in (name, getenv(name).map { String(cString: $0) }) }
        addTeardownBlock {
            for (name, value) in saved {
                if let value { setenv(name, value, 1) } else { unsetenv(name) }
            }
            try? FileManager.default.removeItem(at: home)
        }
        setenv("WALLPAPER_MACHINE_HOME", home.path, 1)
        setenv(ClientPreferences.suiteEnvironmentKey, suite, 1)
        let resources = ClientPaths.managedAssetsURL
        for marker in ["shaders/genericimage2.vert", "shaders/genericimage2.frag",
                       "materials/util/effectpassthrough.json"] {
            let file = resources.appendingPathComponent(marker)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        return resources
    }

    private func write(_ manifest: [String: String]) throws {
        let folder = library.appendingPathComponent("item", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("project.json"))
    }

    private func check(
        videoFormat: (URL) async -> VideoFormatSupport.Verdict = { _ in .unreadable("not inspected") }
    ) async throws {
        try await WallpaperPlaybackPreflight.check(wallpaperID: "item", library: library, videoFormat: videoFormat)
    }

    private func assertThrows(_ message: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await check()
            XCTFail("passed: \(message)", file: file, line: line)
        } catch {}
    }

    private func assertFailure(_ expected: WallpaperPlaybackPreflight.Failure, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await check()
            XCTFail("passed: \(message)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? WallpaperPlaybackPreflight.Failure, expected, message, file: file, line: line)
        }
    }
}
