import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import WallpaperMachine

final class ImageImportTests: XCTestCase {
    private var root: URL!
    private var library: URL { root.appendingPathComponent("managed/Library") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("WallpaperMachine-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    /// A solid picture of the given size, encoded by ImageIO as `type`.
    private func picture(_ name: String, width: Int, height: Int, type: UTType = .png) throws -> URL {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let url = root.appendingPathComponent(name)
        try (output as Data).write(to: url)
        return url
    }

    private func importOne(_ url: URL, policy: WallpaperImportService.DuplicatePolicy = .skip) async throws
        -> WallpaperImportService.Report
    {
        try await WallpaperImportService().importItems([url], into: library, duplicates: policy, progress: { _ in })
    }

    private func manifest(_ id: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: library.appendingPathComponent("\(id)/project.json"))) as? [String: Any])
    }

    func testPictureBecomesStillWebWallpaperKeepingItsBytes() async throws {
        let source = try picture("Sunset <b>.png", width: 64, height: 32)
        let report = try await importOne(source)
        XCTAssertEqual(report.importedIDs, ["image-Sunset <b>.png"])
        let id = try XCTUnwrap(report.importedIDs.first)
        let folder = library.appendingPathComponent(id)
        let json = try manifest(id)
        XCTAssertEqual(json["type"] as? String, "web")
        XCTAssertEqual(json["file"] as? String, "index.html")
        XCTAssertEqual(json["title"] as? String, "Sunset <b>")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("image.png")), try Data(contentsOf: source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("preview.jpg").path))
        // A format the web view shows as it is needs no second copy.
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("display.jpg").path))
        let page = try String(contentsOf: folder.appendingPathComponent("index.html"), encoding: .utf8)
        XCTAssertTrue(page.contains(#"src="image.png""#))
        XCTAssertFalse(page.contains("Sunset"), "the file name never reaches the page's markup")
        let fit = try XCTUnwrap(((json["general"] as? [String: Any])?["properties"] as? [String: Any])?["fit"] as? [String: Any])
        XCTAssertEqual(fit["value"] as? String, "fill", "a wide picture fills the screen")
    }

    func testTallPictureOpensWholeOverItsBackdrop() async throws {
        let report = try await importOne(try picture("Portrait.png", width: 30, height: 60))
        let json = try manifest(try XCTUnwrap(report.importedIDs.first))
        let fit = ((json["general"] as? [String: Any])?["properties"] as? [String: Any])?["fit"] as? [String: Any]
        XCTAssertEqual(fit?["value"] as? String, "blur")
    }

    func testFormatOutsideTheWebViewIsShownFromAJPEGCopy() async throws {
        let source = try picture("Scan.tiff", width: 40, height: 40, type: .tiff)
        let report = try await importOne(source)
        let id = try XCTUnwrap(report.importedIDs.first)
        let folder = library.appendingPathComponent(id)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("image.tiff")), try Data(contentsOf: source))
        let display = try Data(contentsOf: folder.appendingPathComponent("display.jpg"))
        XCTAssertEqual(StillImageWallpaper.pixelSize(of: display)?.width, 40)
        let page = try String(contentsOf: folder.appendingPathComponent("index.html"), encoding: .utf8)
        XCTAssertTrue(page.contains(#"src="display.jpg""#))
    }

    func testUnreadablePictureIsReportedWithoutALibraryEntry() async throws {
        let broken = root.appendingPathComponent("Broken.jpg")
        try Data("not an image".utf8).write(to: broken)
        let report = try await importOne(broken)
        XCTAssertTrue(report.importedIDs.isEmpty)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent("image-Broken.jpg").path))
    }

    func testKeepingBothCopiesOfAPictureKeepsItsPrefix() async throws {
        _ = try await importOne(try picture("Twice.png", width: 20, height: 20))
        // Another picture under the same name is another wallpaper: it is kept beside the first.
        let second = try await importOne(try picture("Twice.png", width: 24, height: 20), policy: .keepBoth)
        let id = try XCTUnwrap(second.importedIDs.first)
        XCTAssertNotEqual(id, "image-Twice.png")
        XCTAssertTrue(id.hasPrefix(WallpaperImportService.imageIDPrefix))
        XCTAssertTrue(second.identical.isEmpty)
    }

    func testKeepingBothNeverCopiesAPictureTheLibraryAlreadyHolds() async throws {
        // A PNG is shown as it is, a TIFF from a JPEG copy; either way the original is what is compared.
        for (name, type) in [("Same.png", UTType.png), ("Scan.tiff", UTType.tiff)] {
            let source = try picture(name, width: 20, height: 20, type: type)
            _ = try await importOne(source)
            let again = try await importOne(source, policy: .keepBoth)
            XCTAssertEqual(again.identical, [name])
            XCTAssertTrue(again.importedIDs.isEmpty)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: library.path).sorted(), ["image-Same.png", "image-Scan.tiff"])
    }

    @MainActor
    func testImportStoreRunsOneImportAndRescansTheLibrary() async throws {
        let imports = LibraryImportStore(library: library)
        var rescans = 0
        imports.refreshLibrary = { rescans += 1 }
        try imports.start([try picture("One.png", width: 8, height: 8)], duplicates: .skip)
        XCTAssertTrue(imports.isBusy)
        XCTAssertThrowsError(try imports.start([try picture("Two.png", width: 8, height: 8)], duplicates: .skip))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while imports.isBusy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard !imports.isBusy else {
            await imports.shutdown()
            XCTFail("The import did not finish before the deadline")
            return
        }
        XCTAssertEqual(imports.report?.importedIDs, ["image-One.png"])
        XCTAssertNil(imports.failure)
        XCTAssertEqual(rescans, 1)
    }

    @MainActor
    func testGifWithCombiningDiacriticsAndSpacesImportsAsWebStillImage() async throws {
        let nfdName = "va\u{0309}y \u{0111}uo\u{0302}i.gif"
        let nfcID = "image-v\u{1EA3}y \u{0111}u\u{00F4}i.gif"
        let source = try picture(nfdName, width: 40, height: 30, type: .gif)
        let report = try await importOne(source)
        let id = try XCTUnwrap(report.importedIDs.first)
        XCTAssertEqual(Array(id.utf8), Array(("image-" + nfdName).utf8))

        let folder = library.appendingPathComponent(id, isDirectory: true)
        let json = try manifest(id)
        XCTAssertEqual(json["type"] as? String, "web")
        XCTAssertEqual(json["file"] as? String, "index.html")
        XCTAssertEqual(json["title"] as? String, "va\u{0309}y \u{0111}uo\u{0302}i")
        let page = try String(contentsOf: folder.appendingPathComponent("index.html"), encoding: .utf8)
        XCTAssertTrue(page.contains(#"src="image.gif""#))
        XCTAssertFalse(page.contains("va\u{0309}y"))
        XCTAssertFalse(page.contains("v\u{1EA3}y"))
        XCTAssertNotNil(WebWallpaperProtocol.canonicalEntryURL(projectURL: folder, entryFile: "index.html"))
        try await WallpaperPlaybackPreflight.check(wallpaperID: id, library: library) { _ in .supported }
        try await WallpaperPlaybackPreflight.check(wallpaperID: nfcID, library: library) { _ in .supported }
    }

    @MainActor
    func testLinkedImportOfNFCFilePublishesExactOnDiskID() async throws {
        let sourceFolder = root.appendingPathComponent("LinkedSource", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let template = try picture("seed.gif", width: 24, height: 24, type: .gif)
        let bytes = try Data(contentsOf: template)

        // Write an NFC filename directly through POSIX open so APFS stores exact NFC bytes,
        // matching files created by browsers, archives, or non-macOS tools.
        let nfcName = "v\u{1EA3}y \u{0111}u\u{00F4}i.gif"
        let rawPath = sourceFolder.path + "/" + nfcName
        let fd = open(rawPath, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            XCTAssertEqual(write(fd, base, buffer.count), buffer.count)
        }
        close(fd)

        guard case .contents(let scanned) = LinkedFolderScanner.scanNow(at: sourceFolder) else {
            return XCTFail("Expected linked folder scan to succeed")
        }
        let item = try XCTUnwrap(scanned.items.first)
        let sourceRoot = try XCTUnwrap(scanned.sourceRoot)
        let report = try await WallpaperImportService().importItems(
            [sourceFolder.appendingPathComponent(item.path)],
            into: library,
            duplicates: .replaceChanged,
            linked: .init(replacingOwned: [:], sourceRoot: sourceRoot, expected: [item.path: item]),
            progress: { _ in }
        )

        let onDiskNames = try FileManager.default.contentsOfDirectory(atPath: library.path)
        XCTAssertEqual(onDiskNames.count, 1)
        let onDiskID = try XCTUnwrap(onDiskNames.first)
        let importedID = try XCTUnwrap(report.importedIDs.first)
        XCTAssertEqual(Array(importedID.utf8), Array(onDiskID.utf8),
                       "importedIDs must match the exact UTF-8 directory name created on disk")
        guard case .imported(let plannedID) = LinkedFolderPlanner.outcome(of: item, in: report) else {
            return XCTFail("Expected linked folder planner to recognize the imported item")
        }
        XCTAssertEqual(Array(plannedID.utf8), Array(onDiskID.utf8),
                       "LinkedFolderPlanner must record the exact UTF-8 library directory spelling")
        XCTAssertNotNil(report.linkedDestinations[plannedID])
        try await WallpaperPlaybackPreflight.check(wallpaperID: plannedID, library: library) { _ in .supported }
    }

    @MainActor
    func testReplacingPreExistingNFCAndNFDDirectoriesPublishesExactOnDiskID() async throws {
        let nfcName = "v\u{1EA3}y \u{0111}u\u{00F4}i.gif"
        let nfdName = "va\u{0309}y \u{0111}uo\u{0302}i.gif"
        let template = try picture("seed-replace.gif", width: 24, height: 24, type: .gif)
        let newBytes = try Data(contentsOf: template)

        for (existingDirName, sourceFileName) in [("image-" + nfcName, nfdName), ("image-" + nfdName, nfcName)] {
            let iterRoot = root.appendingPathComponent("replace-\(UUID().uuidString)", isDirectory: true)
            let iterLib = iterRoot.appendingPathComponent("Library", isDirectory: true)
            let iterSrc = iterRoot.appendingPathComponent("Source", isDirectory: true)
            try FileManager.default.createDirectory(at: iterLib, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: iterSrc, withIntermediateDirectories: true)

            // Create pre-existing installed directory with exact UTF-8 bytes (NFC or NFD).
            let rawExisting = iterLib.path + "/" + existingDirName
            XCTAssertEqual(mkdir(rawExisting, 0o755), 0)
            try Data(#"{"type":"web","title":"Old","file":"index.html"}"#.utf8)
                .write(to: URL(fileURLWithPath: rawExisting + "/project.json"))
            try Data("<!doctype html>".utf8)
                .write(to: URL(fileURLWithPath: rawExisting + "/index.html"))
            try Data("old-image".utf8)
                .write(to: URL(fileURLWithPath: rawExisting + "/image.gif"))

            // Create replacement source file with the opposite UTF-8 normalization on APFS.
            let rawSource = iterSrc.path + "/" + sourceFileName
            let fd = open(rawSource, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
            XCTAssertGreaterThanOrEqual(fd, 0)
            try newBytes.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                XCTAssertEqual(write(fd, base, buffer.count), buffer.count)
            }
            close(fd)

            guard case .contents(let scanned) = LinkedFolderScanner.scanNow(at: iterSrc) else {
                return XCTFail("Expected linked folder scan to succeed")
            }
            let item = try XCTUnwrap(scanned.items.first)
            let sourceRoot = try XCTUnwrap(scanned.sourceRoot)
            let existingIdentity = try XCTUnwrap(
                LinkedFolderDestinationIdentity.read(iterLib.appendingPathComponent(existingDirName, isDirectory: true)))

            let report = try await WallpaperImportService().importItems(
                [iterSrc.appendingPathComponent(item.path)],
                into: iterLib,
                duplicates: .replaceChanged,
                linked: .init(
                    replacingOwned: [item.libraryID: existingIdentity],
                    sourceRoot: sourceRoot,
                    expected: [item.path: item]
                ),
                progress: { _ in }
            )

            let onDiskID = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: iterLib.path).first)
            XCTAssertEqual(Array(onDiskID.utf8), Array(existingDirName.utf8),
                           "exchange must preserve the pre-existing directory's on-disk UTF-8 name")
            let replacedID = try XCTUnwrap(report.replacedIDs.first)
            let importedID = try XCTUnwrap(report.importedIDs.first)
            XCTAssertEqual(Array(replacedID.utf8), Array(onDiskID.utf8),
                           "replacedIDs must match the exact UTF-8 directory name on disk")
            XCTAssertEqual(Array(importedID.utf8), Array(onDiskID.utf8),
                           "importedIDs must match the exact UTF-8 directory name on disk")
            XCTAssertNotNil(report.linkedDestinations[importedID])
        }
    }
}
