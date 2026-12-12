import AppKit
import XCTest
@testable import WallpaperMachine

/// A web wallpaper drawn for a still: it runs in a window nobody sees, stays off the network,
/// and gives nothing when it wanted the network or drew nothing. Every page is a file in a
/// temporary folder; the remote addresses are ones that cannot exist, and are blocked anyway.
@MainActor
final class WebStillRendererTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("web-still-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        XCTAssertFalse(NSApp.windows.contains { $0 is WebStillWindow && $0.isVisible }, "no still window outlives its still")
        try FileManager.default.removeItem(at: root)
    }

    private var configuration: WebStillRenderer.Configuration {
        .init(readyTimeout: .seconds(10), settle: .milliseconds(700), answerTimeout: .seconds(5),
              rules: root.appendingPathComponent("rules", isDirectory: true))
    }

    private func request(_ name: String, page: String, files: [String: Data] = [:]) throws -> WallpaperPreviewRequest {
        let project = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(page.utf8).write(to: project.appendingPathComponent("index.html"))
        for (file, data) in files { try data.write(to: project.appendingPathComponent(file)) }
        return try WallpaperPreviewRequest(.init(
            wallpaperId: name, title: name, kind: .webpage, projectPath: project.path, entryFile: "index.html",
            assetsPath: project.path, propertiesJson: "{}", fps: 30, scalingMode: .fill, scalingFactor: 1, volume: 0,
            engineOptions: nil, lutPath: nil, sceneQuality: .wallpaperEngineDefault))
    }

    /// The still of `page`. A machine with no display to put the window on, or one that keeps it
    /// off screen, cannot try a page at all, which is the renderer's `Unavailable` and no failure
    /// of what is tested here. Rules that do not compile are one: nothing would be tested without them.
    private func still(_ name: String, page: String, files: [String: Data] = [:]) async throws -> Data {
        do {
            return try await WebStillRenderer.jpeg(of: try request(name, page: page, files: files), configuration: configuration)
        } catch let unavailable as WebStillRenderer.Unavailable where !unavailable.reason.contains("blocked") {
            throw XCTSkip("no page can be drawn here: \(unavailable.reason)")
        }
    }

    private func pixels(of jpeg: Data) throws -> (width: Int, height: Int, at: (Double, Double) -> (r: Int, g: Int, b: Int)) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let frame = try XCTUnwrap(DesktopPosterFrame.rgba(image))
        let bytes = [UInt8](frame.pixels)
        return (frame.width, frame.height, { x, y in
            let offset = (Int(Double(frame.height - 1) * y) * frame.width + Int(Double(frame.width - 1) * x)) * 4
            return (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]))
        })
    }

    /// A page that paints only from animation frames, which WebKit calls for a visible document
    /// alone: the left half turns green after a few of them.
    private static let animated = """
        <!doctype html><html><body style="margin:0;background:#000"><canvas id="c" style="position:fixed;inset:0"></canvas>
        <img src="dot.png" alt=""><script src="local.js"></script><script>
        const canvas = document.getElementById('c');
        canvas.width = innerWidth; canvas.height = innerHeight;
        let frames = 0;
        const tick = () => {
          if (++frames < 5) return requestAnimationFrame(tick);
          const context = canvas.getContext('2d');
          context.fillStyle = '#00cc00';
          context.fillRect(0, 0, canvas.width / 2, canvas.height);
        };
        requestAnimationFrame(tick);
        </script></body></html>
        """

    func testAPageRunsAndIsDrawnInAWindowNobodySees() async throws {
        let jpeg = try await still("animated", page: Self.animated, files: [
            "dot.png": try PanelImagePipelineTests.png(width: 2, height: 2), "local.js": Data("window.local = true;".utf8),
        ])
        let picture = try pixels(of: jpeg)
        XCTAssertEqual(picture.width, 1920, "the page is laid out at the size web wallpapers are made for")
        XCTAssertEqual(picture.height, 1080)
        let left = picture.at(0.25, 0.5), right = picture.at(0.75, 0.5)
        XCTAssertGreaterThan(left.g, 150, "its animation frames ran: \(left)")
        XCTAssertLessThan(left.r, 80)
        XCTAssertLessThan(right.g, 60, "and the rest is as the page left it: \(right)")
    }

    func testAPageThatWantsTheNetworkGivesNoStill() async throws {
        let body = #"<body style="margin:0;background:#2255aa"><p style="color:#fff;font:80px sans-serif">drawn</p>"#
        let pages: [(name: String, what: String, page: String)] = [
            ("script", "a script from a remote address",
             "<!doctype html><html>\(body)<script src=\"https://wallpaper.invalid/library.js\"></script></body></html>"),
            ("fetch", "a request the page makes itself",
             "<!doctype html><html>\(body)<script>fetch('https://wallpaper.invalid/data.json').catch(() => {});</script></body></html>"),
            ("importmap", "a module mapped to a remote address",
             "<!doctype html><html><head><script type=\"importmap\">{\"imports\":{\"three\":\"https://wallpaper.invalid/three.js\"}}</script></head>\(body)<script type=\"module\">import 'three';</script></body></html>"),
            ("style", "a picture a style sheet names, which only WebKit sees being asked for",
             "<!doctype html><html>\(body)<div style=\"width:50px;height:50px;background:url(https://wallpaper.invalid/tile.png)\"></div></body></html>"),
        ]
        for item in pages {
            do {
                _ = try await still(item.name, page: item.page)
                XCTFail("\(item.what) was let through or went unnoticed")
            } catch let failure as WebStillRenderer.Failure {
                XCTAssertTrue(failure.reason.contains("needs the network"), "\(item.what): \(failure.reason)")
                XCTAssertTrue(failure.reason.contains("https://wallpaper.invalid"), "the log names where, \(item.what): \(failure.reason)")
                XCTAssertFalse(failure.reason.contains("data.json"), "and not what was asked of it")
            }
        }
    }

    func testAPageThatNamesARemoteAddressWithoutLoadingItStillGivesAStill() async throws {
        let page = """
            <!doctype html><html><body style="margin:0;background:#2255aa">
            <!-- https://wallpaper.invalid/docs --><a href="https://wallpaper.invalid/author">by the author</a>
            <script>const credit = 'https://wallpaper.invalid/license';</script></body></html>
            """
        let picture = try pixels(of: try await still("credit", page: page))
        XCTAssertGreaterThan(picture.at(0.9, 0.9).b, 120, "a link and a comment load nothing")
    }

    func testAPageThatDrawsNothingGivesNoStill() async throws {
        do {
            _ = try await still("black", page: "<!doctype html><html><body style=\"margin:0;background:#000\"></body></html>")
            XCTFail("a blank frame was kept")
        } catch let failure as WebStillRenderer.Failure {
            XCTAssertTrue(failure.reason.contains("blank"), failure.reason)
        }
    }

    func testCancellingTakesThePageAndItsWindowDown() async throws {
        var configuration = configuration
        configuration.settle = .seconds(30)
        let request = try request("slow", page: Self.animated)
        let task = Task { try await WebStillRenderer.jpeg(of: request, configuration: configuration) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let isUp = { NSApp.windows.contains { $0 is WebStillWindow && $0.isVisible } }
        while !isUp(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let wasUp = isUp()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("a cancelled still was made")
        } catch is CancellationError {
            XCTAssertTrue(wasUp, "the page's window was up when the still was cancelled")
        } catch is WebStillRenderer.Unavailable {
            throw XCTSkip("no page can be drawn here")
        }
        XCTAssertFalse(isUp())
    }

    func testTheWindowIsNeverSeenOrInTheWay() throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { throw XCTSkip("no display") }
        let window = WebStillWindow.make(pixels: CGSize(width: 1920, height: 1080), on: screen)
        XCTAssertEqual(window.alphaValue, 0)
        XCTAssertFalse(window.isOpaque)
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertFalse(window.hasShadow)
        XCTAssertFalse(window.canBecomeKey)
        XCTAssertFalse(window.canBecomeMain)
        XCTAssertLessThan(window.level.rawValue, Int(CGWindowLevelForKey(.desktopWindow)), "under the desktop picture")
        XCTAssertTrue(window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .stationary, .ignoresCycle]))
        XCTAssertTrue(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isAccessibilityElement())
        XCTAssertEqual(window.accessibilityChildren()?.count, 0)
        XCTAssertFalse(window.isVisible, "making it does not show it")
        let scale = screen.backingScaleFactor
        XCTAssertEqual(window.frame.size, CGSize(width: 1920 / scale, height: 1080 / scale), "that many pixels of its display")
    }

    func testOnlyAWebPageIsTaken() async throws {
        let scene = try WallpaperPreviewRequest(.init(
            wallpaperId: "scene", title: "scene", kind: .projectScene, projectPath: root.path, entryFile: "scene.json",
            assetsPath: root.path, propertiesJson: "{}", fps: 30, scalingMode: .fill, scalingFactor: 1, volume: 0,
            engineOptions: nil, lutPath: nil, sceneQuality: .wallpaperEngineDefault))
        await XCTAssertThrowsErrorAsync(try await WebStillRenderer.jpeg(of: scene, configuration: self.configuration))
    }

    func testTheLogNamesOnlyWhereAPageWantedToLoadFrom() {
        XCTAssertEqual(WebStillOffline.origin(of: "https://cdn.example.com/three.js?user=42"), "https://cdn.example.com")
        XCTAssertEqual(WebStillOffline.origin(of: "wss://live.example.com:8443/feed"), "wss://live.example.com")
        XCTAssertEqual(WebStillOffline.origin(of: "not an address"), "a remote address")
    }
}
