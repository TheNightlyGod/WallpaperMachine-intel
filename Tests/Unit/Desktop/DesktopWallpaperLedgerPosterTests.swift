import AppKit
import XCTest
@testable import WallpaperMachine

/// Desktops a test lays out, listed in the order it gives them.
@MainActor
private final class LaidOutDesktops: DesktopPictureWorkspace {
    /// What the lock screen's journal names: every poster written so far, the given files, or
    /// nothing, because it cannot be read.
    enum Journal { case everyPoster, names(Set<URL>), unreadable }

    var listed: [DesktopPictureTarget] = []
    var pictures: [DesktopPictureTarget: DesktopPicture] = [:]
    /// What the public API reads for a display.
    var visible: [String: DesktopPicture] = [:]
    var unreadable: Set<DesktopPictureTarget> = []
    var journal = Journal.everyPoster
    private var written: Set<URL> = []

    func targets() -> [DesktopPictureTarget] { listed }
    func currentPicture(target: DesktopPictureTarget) -> DesktopPicture? {
        if target.space == nil, let picture = visible[target.display] { return picture }
        return unreadable.contains(target) ? nil : pictures[target]
    }
    func setPicture(_ picture: DesktopPicture, target: DesktopPictureTarget) async throws {
        pictures[target] = picture
        written.insert(picture.url)
    }
    func referencedPictureURLs(targets: [DesktopPictureTarget]) -> Set<URL> { [] }
    func journaledPictureURLs() throws -> Set<URL> {
        switch journal {
        case .everyPoster: return written
        case .names(let pictures): return pictures
        case .unreadable: throw CocoaError(.fileReadCorruptFile)
        }
    }
}

/// What a real ledger names a poster, which posters a pass deletes and which picture a desktop
/// whose own cannot be put back gets instead.
final class DesktopWallpaperLedgerPosterTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-poster-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    /// A user wallpaper whose file exists, outside every ledger's folder.
    private func picture(_ name: String) throws -> DesktopPicture {
        let url = root.appendingPathComponent("User Pictures/" + name + ".heic")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: url)
        return DesktopPicture(url: url, scaling: Int(NSImageScaling.scaleProportionallyDown.rawValue),
                              allowClipping: true, fill: [0.1, 0.2, 0.3, 1])
    }

    // MARK: - names

    /// The poster a desktop of the display gets for the frame, with one thing changed at a time
    /// from the first row. The name never depends on where the ledger keeps its files.
    private static let names: [(changed: String, display: String, original: DesktopPicture, frame: Data, file: String)]
        = {
        let sonoma = DesktopPicture(
            url: URL(fileURLWithPath: "/Users/Shared/Wallpapers/Sonoma.heic"),
            scaling: Int(NSImageScaling.scaleProportionallyUpOrDown.rawValue), allowClipping: true, fill: [0, 0, 0, 1])
        func changing(_ change: (inout DesktopPicture) -> Void) -> DesktopPicture {
            var picture = sonoma
            change(&picture)
            return picture
        }
        return [
            ("nothing", "1", sonoma, Data([1]),
             "poster-8ef0b6cd6e26a3c45bf1bf6b807b727e659980d6ac5569cb1d2fd1389af93eb1.jpg"),
            ("the display", "2", sonoma, Data([1]),
             "poster-9afad0288857a51b6f43cfd8279bab8f2398da8dc3a2b62e859e365cb2d0064d.jpg"),
            ("the frame", "1", sonoma, Data([2]),
             "poster-d2904f63da3964230c7ed3b47bad9ad24e02ff08c66c1ff7a73f51ec0b81ef5d.jpg"),
            ("the original's file", "1", changing { $0.url = URL(fileURLWithPath: "/Users/Shared/Wallpapers/Beach.jpg") },
             Data([1]), "poster-62096bf319740b7536c2aeb967daebc3a078061e0bf43b9e27cd78e2a55564cb.jpg"),
            ("the original's scaling", "1", changing { $0.scaling = Int(NSImageScaling.scaleNone.rawValue) }, Data([1]),
             "poster-524f95bc749af1f1bf2151973c299a81fe100453c7547354a01dcdbd234d455e.jpg"),
            ("the original's clipping", "1", changing { $0.allowClipping = false }, Data([1]),
             "poster-57a056db9fdfedcd179b00832e5f1ba19336d7393d7ee15c146f40de1a9aaa93.jpg"),
            ("the original's fill", "1", changing { $0.fill = [] }, Data([1]),
             "poster-3ff024cd644609a455205c9cb56f458b4fca731e73b7bb4e1b1c3a92876116f9.jpg"),
            ("the original's native options", "1", changing { $0.nativeOptions = Data([1, 2, 3]) }, Data([1]),
             "poster-dbf37c9fc7e499384e1b1f5da28a9c4544aafc338dca140e1f1b2033d230b21a.jpg"),
        ]
    }()

    @MainActor
    func testAPosterIsNamedAfterItsDisplayItsOriginalAndItsFrame() async throws {
        XCTAssertEqual(Set(Self.names.map(\.file)).count, Self.names.count, "every change, another file")
        for (index, row) in Self.names.enumerated() {
            let desktops = LaidOutDesktops()
            let desktop = DesktopPictureTarget(display: row.display, space: "one")
            desktops.listed = [desktop]
            desktops.pictures = [desktop: row.original]
            let ledger = try DesktopWallpaperLedger(folder: root.appendingPathComponent("names \(index)"), workspace: desktops)
            try await ledger.synchronize(posters: [row.display: row.frame], liveDisplays: [row.display])
            XCTAssertEqual(desktops.pictures[desktop]?.url.lastPathComponent, row.file, "changed: \(row.changed)")
        }
    }

    // MARK: - retention

    /// How the last pass sees display 1: two desktops it can read, two desktops the second of
    /// which it cannot read, or only what the public API shows.
    private enum Layout {
        case spaces, unreadableSpace, publicAPI

        /// Display 1's desktops; the posters are dated by what the first one shows.
        var desktops: [DesktopPictureTarget] {
            self == .publicAPI ? [DesktopPictureTarget(display: "1", space: nil)]
                : [DesktopPictureTarget(display: "1", space: "one"), DesktopPictureTarget(display: "1", space: "two")]
        }
        /// The desktops the last pass cannot read.
        var unreadableAtLast: Set<DesktopPictureTarget> {
            self == .unreadableSpace ? [DesktopPictureTarget(display: "1", space: "two")] : []
        }
    }

    /// Six posters of display 1, numbered oldest first and all kept while the lock screen's
    /// journal names every one, and a legacy poster that names no display; then a pass that
    /// writes nothing while the first desktop shows the poster `shown` and the lock screen's
    /// journal names the posters `journal` (nil: it cannot be read), and keeps the posters `kept`.
    private static let retention: [(layout: Layout, shown: Int, journal: Set<Int>?, kept: Set<Int>)] = [
        (.spaces, 5, [], [5]),
        (.spaces, 5, [1], [1, 5]),
        (.spaces, 5, nil, [0, 1, 2, 3, 4, 5]),
        (.spaces, 0, [], [0, 5]),
        (.spaces, 0, [1], [0, 1, 5]),
        (.spaces, 0, nil, [0, 1, 2, 3, 4, 5]),
        (.unreadableSpace, 5, [], [2, 3, 4, 5]),
        (.unreadableSpace, 5, [1], [1, 2, 3, 4, 5]),
        (.unreadableSpace, 5, nil, [0, 1, 2, 3, 4, 5]),
        (.unreadableSpace, 0, [], [0, 2, 3, 4, 5]),
        (.unreadableSpace, 0, [1], [0, 1, 2, 3, 4, 5]),
        (.unreadableSpace, 0, nil, [0, 1, 2, 3, 4, 5]),
        (.publicAPI, 5, [], [2, 3, 4, 5]),
        (.publicAPI, 5, [1], [1, 2, 3, 4, 5]),
        (.publicAPI, 5, nil, [0, 1, 2, 3, 4, 5]),
        (.publicAPI, 0, [], [0, 2, 3, 4, 5]),
        (.publicAPI, 0, [1], [0, 1, 2, 3, 4, 5]),
        (.publicAPI, 0, nil, [0, 1, 2, 3, 4, 5]),
    ]

    @MainActor
    func testAPassDeletesOnlyThePostersNoDesktopCanStillShow() async throws {
        for (index, row) in Self.retention.enumerated() {
            let name = "\(row.layout), poster \(row.shown) shown, lock screen journal \(String(describing: row.journal))"
            let folder = root.appendingPathComponent("retention \(index)")
            let legacy = try writeLegacyJournal(in: folder)
            let desktops = LaidOutDesktops()
            desktops.listed = row.layout.desktops
            for desktop in desktops.listed { desktops.pictures[desktop] = try picture("before") }
            let dated = desktops.listed[0]
            let ledger = try DesktopWallpaperLedger(folder: folder, workspace: desktops)
            var posters: [URL] = []
            for frame in UInt8(0)..<6 {
                try await ledger.synchronize(posters: ["1": Data([frame])], liveDisplays: ["1"])
                let poster = try XCTUnwrap(desktops.pictures[dated]?.url, name)
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(frame))], ofItemAtPath: poster.path)
                posters.append(poster)
            }
            desktops.unreadable = row.layout.unreadableAtLast
            desktops.pictures[dated] = .poster(posters[row.shown])
            desktops.journal = row.journal.map { .names(Set($0.map { posters[$0] })) } ?? .unreadable
            try await ledger.synchronize(posters: [:], liveDisplays: ["1"])
            let kept = posters.indices.filter { FileManager.default.fileExists(atPath: posters[$0].path) }
            XCTAssertEqual(Set(kept), row.kept, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path), "\(name): the legacy poster")
        }
    }

    /// A journal from before posters named their display, with one poster in it.
    private func writeLegacyJournal(in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = try JSONSerialization.jsonObject(with: JSONEncoder().encode(picture("legacy")))
        try JSONSerialization.data(withJSONObject: ["legacy.png": ["original": original]])
            .write(to: folder.appendingPathComponent("originals.json"))
        let poster = folder.appendingPathComponent("legacy.png")
        try Data([0]).write(to: poster)
        return poster
    }

    // MARK: - originals

    /// Desktop 1a shows an inherited picture when it gets a poster, so what it goes back to comes
    /// from elsewhere: another desktop of display 1, display 1's visible picture, the original the
    /// journal holds for display 1 from a desktop since closed, or the picture of display 2 or
    /// display 3, which is listed first, nil when there is none and 1a gets no poster.
    private static let originals: [(desktop: Bool, visible: Bool, journaled: Bool, display2: Bool, display3: Bool,
                                    back: String?)] = [
        (false, false, false, false, false, nil),
        (false, false, false, false, true, "display 3"),
        (false, false, false, true, false, "display 2"),
        (false, false, false, true, true, "display 2"),
        (false, false, true, false, false, "journaled"),
        (false, false, true, false, true, "journaled"),
        (false, false, true, true, false, "journaled"),
        (false, false, true, true, true, "journaled"),
        (false, true, false, false, false, "visible"),
        (false, true, false, false, true, "visible"),
        (false, true, false, true, false, "visible"),
        (false, true, false, true, true, "visible"),
        (false, true, true, false, false, "visible"),
        (false, true, true, false, true, "visible"),
        (false, true, true, true, false, "visible"),
        (false, true, true, true, true, "visible"),
        (true, false, false, false, false, "desktop"),
        (true, false, false, false, true, "desktop"),
        (true, false, false, true, false, "desktop"),
        (true, false, false, true, true, "desktop"),
        (true, false, true, false, false, "desktop"),
        (true, false, true, false, true, "desktop"),
        (true, false, true, true, false, "desktop"),
        (true, false, true, true, true, "desktop"),
        (true, true, false, false, false, "desktop"),
        (true, true, false, false, true, "desktop"),
        (true, true, false, true, false, "desktop"),
        (true, true, false, true, true, "desktop"),
        (true, true, true, false, false, "desktop"),
        (true, true, true, false, true, "desktop"),
        (true, true, true, true, false, "desktop"),
        (true, true, true, true, true, "desktop"),
    ]

    @MainActor
    func testADesktopWhosePictureIsInheritedGetsTheFirstPictureFoundElsewhere() async throws {
        let inherited = try DesktopSpaceWallpaperAPI.decodePicture([:])
        for (index, row) in Self.originals.enumerated() {
            let name = "desktop \(row.desktop), visible \(row.visible), journaled \(row.journaled), "
                + "display 2 \(row.display2), display 3 \(row.display3)"
            let desktops = LaidOutDesktops()
            let ledger = try DesktopWallpaperLedger(
                folder: root.appendingPathComponent("originals \(index)"), workspace: desktops)
            let closed = DesktopPictureTarget(display: "1", space: "c")
            if row.journaled {
                desktops.listed = [closed]
                desktops.pictures = try [closed: picture("journaled")]
                try await ledger.synchronize(posters: ["1": Data([1])], liveDisplays: ["1"])
            }
            let inheriting = DesktopPictureTarget(display: "1", space: "a")
            let laidOut: [(desktop: DesktopPictureTarget, picture: String, present: Bool)] = [
                (DesktopPictureTarget(display: "3", space: "a"), "display 3", row.display3),
                (DesktopPictureTarget(display: "2", space: "a"), "display 2", row.display2),
                (DesktopPictureTarget(display: "1", space: "b"), "desktop", row.desktop),
            ]
            desktops.listed = laidOut.filter(\.present).map(\.desktop) + [inheriting]
            for item in laidOut where item.present { desktops.pictures[item.desktop] = try picture(item.picture) }
            desktops.pictures[inheriting] = inherited
            if row.visible { desktops.visible["1"] = try picture("visible") }
            do {
                try await ledger.synchronize(posters: ["1": Data([2])], liveDisplays: ["1"])
                try await ledger.restoreAll()
                XCTAssertEqual(desktops.pictures[inheriting], try row.back.map(picture), name)
            } catch {
                XCTAssertNil(row.back, "\(name): \(error)")
                XCTAssertEqual(desktops.pictures[inheriting], inherited, name)
            }
        }
    }
}
