import XCTest
@testable import WallpaperMachine

/// Batch deletion must trash every valid wallpaper even when one entry fails,
/// report the failure per id, and refresh the library exactly once.
@MainActor
final class BatchDeletionTests: XCTestCase {
    private var home: URL!
    private var library: URL { home.appendingPathComponent("Library") }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for id in ["a", "b", "c"] {
            try FileManager.default.createDirectory(
                at: library.appendingPathComponent(id), withIntermediateDirectories: true)
        }
        setenv("WALLPAPER_MACHINE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("WALLPAPER_MACHINE_HOME")
        try FileManager.default.removeItem(at: home)
    }

    func testContinuesPastFailuresAndRefreshesOnce() async throws {
        let bridge = CountingBridge(noPointer: .init())
        let store = BridgeStore(bridge: bridge)
        var recycled: [String] = []
        let report = try await store.deleteWallpapersAsync(ids: ["a", "missing", "b", "c"]) { url in
            if url.lastPathComponent == "b" { throw CocoaError(.fileWriteNoPermission) }
            recycled.append(url.lastPathComponent)
            try FileManager.default.removeItem(at: url)
        }

        XCTAssertEqual(report.deleted, ["a", "c"])
        XCTAssertEqual(report.failures.map(\.id), ["missing", "b"])
        XCTAssertEqual(recycled, ["a", "c"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.appendingPathComponent("b").path))
        XCTAssertEqual(bridge.refreshes, 1)
    }

    func testNothingDeletedSkipsRefresh() async throws {
        let bridge = CountingBridge(noPointer: .init())
        let store = BridgeStore(bridge: bridge)
        let report = try await store.deleteWallpapersAsync(ids: ["missing", "../outside"]) { _ in
            XCTFail("Must not recycle an invalid id")
        }
        XCTAssertTrue(report.deleted.isEmpty)
        XCTAssertEqual(report.failures.count, 2)
        XCTAssertEqual(bridge.refreshes, 0)
    }

    func testBridgeStoreCanonicalizesNFCAndNFDWallpaperIDsAcrossBridgeBoundary() async throws {
        let nfd = "image-va\u{0309}y \u{0111}uo\u{0302}i.gif"
        let nfc = "image-v\u{1EA3}y \u{0111}u\u{00F4}i.gif"
        let wrongCase = "image-V\u{1EA3}y \u{0111}u\u{00F4}i.gif"

        for (bridgeID, callerID) in [(nfd, nfc), (nfc, nfd)] {
            // Create the wallpaper project directory on disk with the bridge's exact UTF-8 spelling.
            let rawFolder = library.path + "/" + bridgeID
            try? FileManager.default.removeItem(atPath: rawFolder)
            XCTAssertEqual(mkdir(rawFolder, 0o755), 0)
            let manifestData = Data(#"{"type":"web","title":"Fixture","file":"index.html"}"#.utf8)
            try manifestData.write(to: URL(fileURLWithPath: rawFolder + "/project.json"))
            try Data("<!doctype html>".utf8).write(to: URL(fileURLWithPath: rawFolder + "/index.html"))

            let bridge = ByteExactBridge(noPointer: .init())
            bridge.installedIDs = [bridgeID]
            let store = BridgeStore(bridge: bridge)
            try await store.refreshAllAsync()

            // Case-only mismatch must never be folded into a match.
            do {
                try await store.activateWallpaperAsync(id: wrongCase, displayId: "primary", origin: .user)
                XCTFail("Case-only mismatch must not match an installed wallpaper")
            } catch {}

            // Every Swift -> Rust operation invoked with the opposite canonical normalization form
            // must forward the exact UTF-8 spelling the bridge holds.
            try await store.selectWallpaperAsync(id: callerID)
            try await store.activateWallpaperAsync(id: callerID, displayId: "primary", origin: .user)
            XCTAssertTrue(store.isWallpaperActive(id: callerID, displayId: "primary"))

            let options = try await store.wallpaperOptionsSnapshotAsync(wallpaperId: callerID)
            XCTAssertEqual(Array(options.wallpaperId.utf8), Array(bridgeID.utf8))
            try await store.editPropertyAsync(wallpaperId: callerID, propertyId: "fit", value: .string(value: "fit"))
            try await store.applyWallpaperOptionsAsync(wallpaperId: callerID, userInitiated: true)

            try await store.reapplyWallpaperAsync(id: callerID, displayId: "primary")
            try await store.reloadWallpaperAsync(id: callerID)

            // Preload + completion round-trip must close the load-journal ticket on both success and failure.
            _ = try await store.preloadDesktopWallpaperAsync(displayID: 1, wallpaperID: callerID)
            XCTAssertEqual(bridge.openPreloads.count, 1)
            try await store.completeDesktopPreloadAsync(displayID: 1, wallpaperID: callerID, succeeded: true)
            XCTAssertTrue(bridge.openPreloads.isEmpty)

            _ = try await store.preloadDesktopWallpaperAsync(displayID: 1, wallpaperID: callerID)
            try await store.completeDesktopPreloadAsync(displayID: 1, wallpaperID: callerID, succeeded: false)
            XCTAssertTrue(bridge.openPreloads.isEmpty)

            var recycledPaths: [String] = []
            let report = try await store.deleteWallpapersAsync(ids: [callerID]) { url in
                recycledPaths.append(url.path)
                try FileManager.default.removeItem(at: url)
            }
            XCTAssertTrue(report.failures.isEmpty, "Unexpected failures: \(report.failures)")
            XCTAssertNil(report.playbackError)
            XCTAssertEqual(report.deleted.count, 1)
            XCTAssertEqual(recycledPaths.count, 1)
            XCTAssertTrue(bridge.receivedIDs.allSatisfy { $0.utf8.elementsEqual(bridgeID.utf8) },
                          "Bridge must only receive exact UTF-8 bytes matching its snapshot")
        }
    }
}

private final class ByteExactBridge: WallpaperBridge {
    var installedIDs: [String] = []
    var assignments: [String: String] = [:]
    var selected: String?
    var dirty = false
    private(set) var receivedIDs: [String] = []
    private(set) var openPreloads: [(UInt32, String)] = []

    private func requireExactInstalled(_ id: String, operation: String) throws {
        receivedIDs.append(id)
        guard installedIDs.contains(where: { $0.utf8.elementsEqual(id.utf8) }) else {
            throw WallpaperActionError(message: "\(operation): unknown wallpaper UTF-8 bytes for \(id)")
        }
    }

    private func optionsSnapshot(for id: String) -> BridgeWallpaperOptionsSnapshot {
        BridgeSnapshotFixtures.options(
            wallpaperId: id, title: id, kind: .webpage, dirty: dirty,
            displayConfigurations: [
                .init(displayId: "primary", title: "primary", enabled: assignments["primary"]?.utf8.elementsEqual(id.utf8) == true,
                      scalingMode: .fill, scalingFactor: 1, framing: .centered, targetFps: 30,
                      maxFps: 60, muted: true, volume: 0, dirty: false, canRestoreDefaults: false)
            ])
    }

    private var bundle: BridgeSnapshotBundle {
        let active = Array(Set(assignments.values))
        return BridgeSnapshotBundle(
            app: BridgeAppSnapshot(playbackState: .playing, selectedWallpaperId: selected, activeWallpaperIds: active, errors: [], heldWallpaperIds: []),
            library: BridgeLibrarySnapshot(
                wallpapers: installedIDs.map { id in
                    BridgeWallpaperEntry(id: id, title: id, kind: .webpage, supported: true,
                                         active: active.contains(where: { $0.utf8.elementsEqual(id.utf8) }),
                                         selected: selected?.utf8.elementsEqual(id.utf8) == true, previewPath: nil)
                },
                scanStatus: BridgeLibraryScanStatus(scanning: false, done: UInt64(installedIDs.count), total: UInt64(installedIDs.count)),
                sceneCount: 0, videoCount: 0, webpageCount: UInt64(installedIDs.count), unknownCount: 0),
            wallpaperOptions: selected.map(optionsSnapshot(for:)),
            monitorInformation: BridgeMonitorInformationSnapshot(rows: [
                BridgeMonitorInfoRow(displayId: "primary", title: "primary", wallpaperId: assignments["primary"] ?? "",
                                     wallpaperTitle: assignments["primary"] ?? "", mirrorTargetDisplayId: nil,
                                     mirrorTargetTitle: nil, scalingMode: "fill", targetFps: "30", audioResponse: false)
            ]),
            settings: BridgeSnapshotFixtures.settings(displays: [
                BridgeDisplaySettingsRow(displayId: "primary", title: "primary", enabled: true, mode: .standalone,
                                         mirrorTargets: [], selectedMirrorTarget: nil, scalingMode: .fill, scalingFactor: 1,
                                         targetFps: 30, maxFps: 60, muted: true, volume: 0)
            ]))
    }

    private func mutation(for id: String) -> BridgeWallpaperMutationBundle {
        let current = bundle
        return BridgeWallpaperMutationBundle(
            app: current.app, library: current.library, wallpaperOptions: optionsSnapshot(for: id),
            monitorInformation: current.monitorInformation, settings: current.settings)
    }

    override func allSnapshots() async throws -> BridgeSnapshotBundle { bundle }
    override func refreshLibrary() async throws -> BridgeSnapshotBundle { bundle }

    override func selectWallpaper(id: String) async throws -> BridgeSnapshotBundle {
        try requireExactInstalled(id, operation: "selectWallpaper")
        selected = id
        return bundle
    }

    override func wallpaperOptionsSnapshot(wallpaperId: String) async throws -> BridgeWallpaperOptionsSnapshot {
        try requireExactInstalled(wallpaperId, operation: "wallpaperOptionsSnapshot")
        return optionsSnapshot(for: wallpaperId)
    }

    override func setDisplayConfigEnabled(wallpaperId: String, displayId: String, enabled: Bool) async throws -> BridgeWallpaperMutationBundle {
        try requireExactInstalled(wallpaperId, operation: "setDisplayConfigEnabled")
        if enabled { assignments[displayId] = wallpaperId } else if assignments[displayId]?.utf8.elementsEqual(wallpaperId.utf8) == true { assignments[displayId] = nil }
        return mutation(for: wallpaperId)
    }

    override func editProperty(wallpaperId: String, propertyId: String, value: BridgePropertyValue) async throws -> BridgeWallpaperMutationBundle {
        try requireExactInstalled(wallpaperId, operation: "editProperty")
        dirty = true
        return mutation(for: wallpaperId)
    }

    override func applyWallpaperOptions(wallpaperId: String, userInitiated: Bool) async throws -> BridgeWallpaperMutationBundle {
        try requireExactInstalled(wallpaperId, operation: "applyWallpaperOptions")
        dirty = false
        return mutation(for: wallpaperId)
    }

    override func ejectWallpaperFromDisplay(displayId: String, wallpaperId: String) async throws -> BridgeDisplayMutationBundle {
        receivedIDs.append(wallpaperId)
        guard let active = assignments[displayId], active.utf8.elementsEqual(wallpaperId.utf8) else {
            throw WallpaperActionError(message: "wallpaper \(wallpaperId) is not active on display \(displayId)")
        }
        assignments[displayId] = nil
        let current = bundle
        return BridgeDisplayMutationBundle(
            app: current.app, library: current.library, monitorInformation: current.monitorInformation, settings: current.settings)
    }

    override func preloadDesktopWallpaper(displayId: UInt32, wallpaperId: String) async throws -> BridgeDesktopPreload {
        try requireExactInstalled(wallpaperId, operation: "preloadDesktopWallpaper")
        openPreloads.append((displayId, wallpaperId))
        return BridgeDesktopPreload(web: nil, video: nil)
    }

    override func completeDesktopPreload(displayId: UInt32, wallpaperId: String, succeeded: Bool) async throws {
        receivedIDs.append(wallpaperId)
        guard let index = openPreloads.firstIndex(where: { $0.0 == displayId && $0.1.utf8.elementsEqual(wallpaperId.utf8) }) else {
            throw WallpaperActionError(message: "completeDesktopPreload: no open preload matching UTF-8 bytes for \(wallpaperId)")
        }
        openPreloads.remove(at: index)
    }
}

private final class CountingBridge: WallpaperBridge {
    var refreshes = 0

    override func refreshLibrary() async throws -> BridgeSnapshotBundle {
        refreshes += 1
        return BridgeSnapshotBundle(
            app: BridgeAppSnapshot(playbackState: .paused, selectedWallpaperId: nil, activeWallpaperIds: [], errors: [], heldWallpaperIds: []),
            library: BridgeLibrarySnapshot(
                wallpapers: [], scanStatus: BridgeLibraryScanStatus(scanning: false, done: 0, total: 0),
                sceneCount: 0, videoCount: 0, webpageCount: 0, unknownCount: 0),
            wallpaperOptions: nil,
            monitorInformation: BridgeMonitorInformationSnapshot(rows: []),
            settings: BridgeSnapshotFixtures.settings())
    }
}
