import ImageIO
import Observation
import XCTest
@testable import WallpaperMachine

/// The stills kept of wallpapers as they looked on a desktop: scaled down, one per wallpaper,
/// kept across launches and forgotten with the wallpaper. Only a temporary folder is touched.
@MainActor
final class WallpaperStillStoreTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("wallpaper-stills-" + UUID().uuidString)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func store() -> WallpaperStillStore {
        let folder = folder!
        return WallpaperStillStore(folder: { folder })
    }

    private var files: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }

    /// A poster as the desktop sync hands it over: a JPEG of the display's size.
    private func poster(width: Int, height: Int) throws -> Data {
        try WallpaperStillStore.scaled(try PanelImagePipelineTests.png(width: width, height: height), longSide: max(width, height))
    }

    private func size(of file: URL) throws -> CGSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return CGSize(width: image.width, height: image.height)
    }

    func testADesktopPosterIsKeptScaledDownUnderItsWallpaper() async throws {
        let stills = store()
        XCTAssertNil(stills.still(for: "ocean"))
        XCTAssertTrue(files.isEmpty, "nothing is written, and no folder made, before a still is kept")

        stills.keepDesktopPoster(try poster(width: 3440, height: 1440), of: "ocean")
        await stills.settled()
        let still = try XCTUnwrap(stills.still(for: "ocean"))
        XCTAssertEqual(still.file.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(try size(of: still.file).width, CGFloat(WallpaperStillStore.longSide), "never the display's full size")
        XCTAssertEqual(try size(of: still.file).height, 670, accuracy: 1)
        XCTAssertNil(stills.still(for: "forest"))
        XCTAssertEqual(files.count, 1)
    }

    func testAPosterSmallerThanAStillKeepsItsSize() async throws {
        let stills = store()
        stills.keepDesktopPoster(try poster(width: 1280, height: 720), of: "ocean")
        await stills.settled()
        XCTAssertEqual(try size(of: try XCTUnwrap(stills.still(for: "ocean")).file), CGSize(width: 1280, height: 720))
    }

    func testTheSamePosterSettlingAgainWritesNothingAndANewOneMovesTheStamp() async throws {
        let stills = store()
        let first = try poster(width: 2000, height: 1000)
        stills.keepDesktopPoster(first, of: "ocean")
        await stills.settled()
        let kept = try XCTUnwrap(stills.still(for: "ocean"))
        let revision = stills.revision

        stills.keepDesktopPoster(first, of: "ocean")
        await stills.settled()
        XCTAssertEqual(stills.revision, revision, "a periodic retake of an unchanged picture costs no write")
        XCTAssertEqual(stills.still(for: "ocean"), kept)

        stills.keepDesktopPoster(try poster(width: 1000, height: 2000), of: "ocean")
        await stills.settled()
        let replaced = try XCTUnwrap(stills.still(for: "ocean"))
        XCTAssertEqual(replaced.file, kept.file, "one file per wallpaper")
        XCTAssertGreaterThan(replaced.stamp, kept.stamp, "an image cache takes the replacement for another picture")
        XCTAssertEqual(try size(of: replaced.file).height, CGFloat(WallpaperStillStore.longSide))
        XCTAssertEqual(files.count, 1)
    }

    func testStillsOutliveTheStoreThatKeptThem() async throws {
        let first = store()
        first.keepDesktopPoster(try poster(width: 800, height: 600), of: "ocean")
        first.keepDesktopPoster(try poster(width: 800, height: 600), of: "../forest")
        await first.settled()
        XCTAssertEqual(files.count, 2, "any wallpaper id is a safe name on disk")

        let relaunched = store()
        XCTAssertEqual(relaunched.count, 2)
        XCTAssertEqual(relaunched.still(for: "ocean")?.file, first.still(for: "ocean")?.file)
        XCTAssertNotNil(relaunched.still(for: "../forest"))
        XCTAssertNil(relaunched.still(for: "desert"))

        // The first still written after a relaunch is still newer than everything on disk.
        let before = try XCTUnwrap(relaunched.still(for: "ocean"))
        relaunched.keepDesktopPoster(try poster(width: 640, height: 480), of: "ocean")
        await relaunched.settled()
        XCTAssertGreaterThan(try XCTUnwrap(relaunched.still(for: "ocean")).stamp, before.stamp)
    }

    func testAWallpaperThatLeftTheLibraryLosesItsStill() async throws {
        let stills = store()
        for id in ["a", "b", "c"] { stills.keepDesktopPoster(try poster(width: 400, height: 300), of: id) }
        await stills.settled()
        let revision = stills.revision

        stills.retain(wallpaperIDs: ["a", "b", "c", "d"])
        XCTAssertEqual(stills.revision, revision, "nothing left, nothing changed")
        stills.retain(wallpaperIDs: ["b"])
        XCTAssertNil(stills.still(for: "a"))
        XCTAssertNotNil(stills.still(for: "b"))
        XCTAssertNil(stills.still(for: "c"))
        XCTAssertEqual(files.count, 1, "forgotten on disk too")
        XCTAssertGreaterThan(stills.revision, revision)
    }

    func testAFrameMadeAsideFillsOnlyAnEmptyPlaceAndADesktopPosterReplacesIt() async throws {
        let stills = store()
        let frame = try poster(width: 1920, height: 1080)
        var reads = 0
        stills.keepFrame(of: "clip") { frame }
        await stills.settled()
        let fromVideo = try XCTUnwrap(stills.still(for: "clip"))
        XCTAssertEqual(try size(of: fromVideo.file).width, CGFloat(WallpaperStillStore.longSide))

        stills.keepFrame(of: "clip") {
            await MainActor.run { reads += 1 }
            return frame
        }
        await stills.settled()
        XCTAssertEqual(reads, 0, "a wallpaper that has a still does not have its video read")
        XCTAssertEqual(stills.still(for: "clip"), fromVideo)

        stills.keepDesktopPoster(try poster(width: 1000, height: 1000), of: "clip")
        await stills.settled()
        let fromDesktop = try XCTUnwrap(stills.still(for: "clip"))
        XCTAssertGreaterThan(fromDesktop.stamp, fromVideo.stamp)
        XCTAssertEqual(try size(of: fromDesktop.file), CGSize(width: 1000, height: 1000), "how it is drawn wins over a bare frame")
    }

    func testAVideoThatCannotBeReadOrAPosterThatIsNoPictureKeepsNothing() async throws {
        let stills = store()
        stills.keepFrame(of: "broken") { throw VideoPoster.Failure(reason: "no decoder") }
        stills.keepDesktopPoster(Data([1, 2, 3]), of: "garbage")
        stills.keepDesktopPoster(Data(), of: "empty")
        await stills.settled()
        XCTAssertNil(stills.still(for: "broken"))
        XCTAssertNil(stills.still(for: "garbage"))
        XCTAssertNil(stills.still(for: "empty"))
        XCTAssertEqual(stills.revision, 0)
        XCTAssertTrue(files.isEmpty)
    }

    func testReadingAStillFollowsTheStore() async throws {
        let stills = store()
        let changed = expectation(description: "the store announces the still")
        withObservationTracking {
            _ = stills.still(for: "ocean")
        } onChange: {
            changed.fulfill()
        }
        stills.keepDesktopPoster(try poster(width: 400, height: 300), of: "ocean")
        await fulfillment(of: [changed], timeout: 5)
    }

    /// A still picture as the importer and the pixiv packager write one: the image beside the
    /// app's own page that shows it.
    @discardableResult
    private func stillImage(_ id: String, picture: Data, in library: URL) throws -> URL {
        let wallpaper = library.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: wallpaper, withIntermediateDirectories: true)
        try picture.write(to: wallpaper.appendingPathComponent("image.png"))
        let size = try XCTUnwrap(StillImageWallpaper.pixelSize(of: picture))
        let manifest: [String: Any] = [
            "type": "web", "file": StillImageWallpaper.entryFile,
            "general": ["properties": StillImageWallpaper.properties(fit: .fill)],
            "image": ["file": "image.png", "width": size.width, "height": size.height],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: wallpaper.appendingPathComponent("project.json"))
        try Data(StillImageWallpaper.page(showing: "image.png", fit: .fill).utf8)
            .write(to: wallpaper.appendingPathComponent(StillImageWallpaper.entryFile))
        return wallpaper
    }

    func testAStillImageWallpaperGivesThePictureItShowsAsItsStill() async throws {
        let library = folder.appendingPathComponent("library", isDirectory: true)
        let picture = try PanelImagePipelineTests.png(width: 3200, height: 1800)
        try stillImage("image-coast.png", picture: picture, in: library)
        XCTAssertEqual(try WallpaperStillStore.picture(ofWallpaper: "image-coast.png", in: library), picture)

        let stills = store()
        stills.keepFrame(of: "image-coast.png") { try WallpaperStillStore.picture(ofWallpaper: "image-coast.png", in: library) }
        await stills.settled()
        let kept = try XCTUnwrap(stills.still(for: "image-coast.png"))
        XCTAssertEqual(try size(of: kept.file), CGSize(width: 1600, height: 900), "scaled down like every still")
    }

    func testOnlyAPageTheAppMadeAroundAPictureGivesOne() async throws {
        let library = folder.appendingPathComponent("library", isDirectory: true)
        let picture = try PanelImagePipelineTests.png(width: 64, height: 36)
        let wallpaper = try stillImage("image-coast.png", picture: picture, in: library)
        func assertNoFrame(_ id: String, _ message: String) {
            XCTAssertThrowsError(try WallpaperStillStore.picture(ofWallpaper: id, in: library), message) {
                XCTAssertTrue($0 is WallpaperStillStore.NoFrame, "\($0)")
            }
        }
        assertNoFrame("image-missing.png", "no such wallpaper")
        assertNoFrame("../library/image-coast.png", "an id that is a path")

        // A page an author wrote, or changed, is a web page like any other, whatever it shows.
        try Data("<html><img src=\"image.png\"></html>".utf8)
            .write(to: wallpaper.appendingPathComponent(StillImageWallpaper.entryFile))
        assertNoFrame("image-coast.png", "a page that is not the app's own")

        // A web page without a picture says so without a failure in the log or a file on disk.
        let stills = store()
        stills.keepFrame(of: "image-coast.png") { try WallpaperStillStore.picture(ofWallpaper: "image-coast.png", in: library) }
        await stills.settled()
        XCTAssertNil(stills.still(for: "image-coast.png"))
        XCTAssertTrue(files.filter { $0.pathExtension == WallpaperStillStore.fileExtension }.isEmpty)
    }

    func testAVideoWallpapersFrameIsReadOnlyFromItsOwnFolder() async throws {
        let wallpaper = folder.appendingPathComponent("library/clip", isDirectory: true)
        try FileManager.default.createDirectory(at: wallpaper, withIntermediateDirectories: true)
        func manifest(_ object: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: wallpaper.appendingPathComponent("project.json"))
        }
        try manifest(["type": "scene", "file": "scene.json"])
        await XCTAssertThrowsErrorAsync(try await WallpaperStillStore.videoFrame(ofWallpaperIn: wallpaper), "not a video")
        try manifest(["type": "video", "file": "../../outside.mp4"])
        try Data([0]).write(to: folder.appendingPathComponent("outside.mp4"))
        await XCTAssertThrowsErrorAsync(try await WallpaperStillStore.videoFrame(ofWallpaperIn: wallpaper), "a file outside the folder")
        try manifest(["type": "video", "file": "missing.mp4"])
        await XCTAssertThrowsErrorAsync(try await WallpaperStillStore.videoFrame(ofWallpaperIn: wallpaper), "no such file")
    }
}
